#!/usr/bin/env python3
"""絮语后端：App 只连这里，模型和密钥都留在服务器上。

- 监听 127.0.0.1:8095，nginx 把 https://rakazo.laiapi.cn:8443/xuyu/api/ 转到这里
- App 用访问密码（XUYU_ACCESS_CODE）认证
- claude-code 用 Claude Agent SDK 直接驱动（agents/claude_sdk.py），
  其余模型经本机 agent-bridge（127.0.0.1:8000）转发（agents/bridge.py）

v1（旧版 App 用）：原样转发 GET /v1/models、POST /v1/chat/completions 到 agent-bridge。

v2（新版 App 用）：对话和回复都存在服务器上，回复在后台跑，和手机的连接无关。
  GET    /v2/models
  GET    /v2/conversations                       对话列表
  GET    /v2/conversations/{id}                  对话详情（消息 + 每条回复的过程事件）
  PATCH  /v2/conversations/{id}                  改标题 {"title"}
  DELETE /v2/conversations/{id}
  POST   /v2/conversations/{id}/messages         发消息 {"text","model","system"?}；对话不存在就新建，
                                                 上一条还在跑就排在后面
  GET    /v2/runs/{id}/events?after=N            SSE：从第 N 个事件之后回放，再实时跟随，结束时发 end
  POST   /v2/runs/{id}/stop                      停止（排队中的直接取消）
事件格式见 agents/__init__.py。
"""
import asyncio
import hmac
import http.client
import json
import os
import re
import sqlite3
import sys
import threading
import time
import traceback
import unicodedata
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# 密钥读进来以后从环境变量里拿掉，免得传给 Claude Code 子进程
UP_KEY = os.environ.pop("AGENT_API_KEY")
ACCESS = os.environ.pop("XUYU_ACCESS_CODE").strip()
os.environ.pop("ATOMIC_SERVE_KEY", None)

LISTEN = ("127.0.0.1", int(os.getenv("XUYU_PORT", "8095")))
UP_HOST = os.getenv("XUYU_UPSTREAM_HOST", "127.0.0.1")
UP_PORT = int(os.getenv("XUYU_UPSTREAM_PORT", "8000"))
DB_PATH = os.getenv("XUYU_DB", "/var/lib/xuyu/xuyu.db")
V1_ALLOWED = {("GET", "/v1/models"), ("POST", "/v1/chat/completions")}
MAX_BODY = 20 * 1024 * 1024
FORCE_STOP_AFTER = int(os.getenv("XUYU_FORCE_STOP_AFTER", "45"))   # 请求停止后这么久还没结束，就直接取消
MAX_RUNTIME = 7200


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def strip_hidden(s):
    """去掉 agent-bridge 嵌在回复里的零宽令牌（这里按对话 ID 续接，不需要它们）。"""
    return "".join(ch for ch in s if unicodedata.category(ch) != "Cf" or ch == "\u200d")


# ================= 数据库 =================

db_lock = threading.RLock()
db = None
changed = threading.Condition()     # 有新事件时通知等待中的 SSE
gen = [0]


def db_init():
    global db
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    db = sqlite3.connect(DB_PATH, check_same_thread=False, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    db.executescript("""
    CREATE TABLE IF NOT EXISTS conversations(
        id TEXT PRIMARY KEY, title TEXT, model TEXT, created_at REAL, updated_at REAL);
    CREATE TABLE IF NOT EXISTS messages(
        id TEXT PRIMARY KEY, conv_id TEXT, ord INTEGER, role TEXT, content TEXT,
        status TEXT, model TEXT, run_id TEXT, created_at REAL);
    CREATE INDEX IF NOT EXISTS messages_conv ON messages(conv_id, ord);
    CREATE TABLE IF NOT EXISTS runs(
        id TEXT PRIMARY KEY, conv_id TEXT, asst_msg_id TEXT, model TEXT, request TEXT,
        status TEXT, error TEXT, created_at REAL, finished_at REAL);
    CREATE INDEX IF NOT EXISTS runs_conv ON runs(conv_id);
    CREATE TABLE IF NOT EXISTS events(
        run_id TEXT, seq INTEGER, type TEXT, data TEXT, PRIMARY KEY(run_id, seq));
    CREATE TABLE IF NOT EXISTS agent_state(
        conv_id TEXT, agent TEXT, state TEXT, PRIMARY KEY(conv_id, agent));
    """)
    cols = {r[1] for r in db.execute("PRAGMA table_info(runs)")}
    for col in ("user_text", "system", "started_at"):
        if col not in cols:
            db.execute(f"ALTER TABLE runs ADD COLUMN {col} {'REAL' if col == 'started_at' else 'TEXT'}")


def q(sql, args=()):
    with db_lock:
        return [dict(r) for r in db.execute(sql, args).fetchall()]


def q1(sql, args=()):
    rows = q(sql, args)
    return rows[0] if rows else None


def x(sql, args=()):
    with db_lock:
        db.execute(sql, args)


def notify():
    with changed:
        gen[0] += 1
        changed.notify_all()


def add_event(run_id, typ, data):
    with db_lock:
        seq = db.execute("SELECT COALESCE(MAX(seq), 0) FROM events WHERE run_id=?", (run_id,)).fetchone()[0] + 1
        db.execute("INSERT INTO events(run_id, seq, type, data) VALUES(?,?,?,?)",
                   (run_id, seq, typ, json.dumps(data, ensure_ascii=False)))
    notify()
    return seq


def load_events(run_id):
    return [{"seq": e["seq"], "type": e["type"], "data": json.loads(e["data"])}
            for e in q("SELECT seq, type, data FROM events WHERE run_id=? ORDER BY seq", (run_id,))]


# ================= 一次回复的上下文（交给智能体） =================

class RunContext:
    DELTA_FLUSH = 0.15   # 逐字输出攒一小段再存一次，免得每个字一行

    def __init__(self, run, conv, history, agent, resumed):
        self.run_id = run["id"]
        self.conv_id = run["conv_id"]
        self.model = run["model"]
        self.text = run["user_text"] or ""
        self.system = run["system"] or ""
        self.title = conv["title"] if conv else ""
        self.history = history
        self.agent_id = agent.id
        st = q1("SELECT state FROM agent_state WHERE conv_id=? AND agent=?", (self.conv_id, agent.id))
        self.state = json.loads(st["state"]) if st else {}
        self.resumed = resumed
        self.stop_requested = False
        self.closed = False
        self.loop = None
        self.task = None
        self._buf = None          # [kind, block, text, t0]
        self._block = 0
        self._texts = {}          # block -> 文字（用来拼出停止时已有的回答）
        self._last_text_block = None

    # ---- 智能体调用 ----
    def emit(self, typ, data):
        if self.closed:
            return
        self.flush()
        if typ == "text":
            b = self.next_block()
            self._texts[b] = data.get("text", "")
            self._last_text_block = b
        add_event(self.run_id, typ, data)

    def emit_threadsafe(self, typ, data):
        if self.loop is not None:
            self.loop.call_soon_threadsafe(self.emit, typ, data)

    def delta(self, kind, block, text):
        if self.closed or not text:
            return
        if kind == "text":
            self._texts[block] = self._texts.get(block, "") + text
            self._last_text_block = block
        b = self._buf
        if b and (b[0], b[1]) == (kind, block):
            b[2] += text
        else:
            self.flush()
            self._buf = b = [kind, block, text, time.monotonic()]
        if time.monotonic() - b[3] >= self.DELTA_FLUSH or len(b[2]) > 400:
            self.flush()

    def flush(self):
        b, self._buf = self._buf, None
        if b and b[2]:
            add_event(self.run_id, f"{b[0]}_delta", {"block": b[1], "text": b[2]})

    def flush_if_stale(self):
        if self._buf and time.monotonic() - self._buf[3] >= self.DELTA_FLUSH:
            self.flush()

    def next_block(self):
        self._block += 1
        return self._block

    def partial_text(self):
        if self._last_text_block is None:
            return ""
        return self._texts.get(self._last_text_block, "").strip()

    def save_state(self, state):
        self.state = state
        x("INSERT OR REPLACE INTO agent_state VALUES(?,?,?)",
          (self.conv_id, self.agent_id, json.dumps(state, ensure_ascii=False)))

    def save_request(self, req):
        x("UPDATE runs SET request=? WHERE id=?", (json.dumps(req, ensure_ascii=False), self.run_id))

    def saved_request(self):
        r = q1("SELECT request FROM runs WHERE id=?", (self.run_id,))
        try:
            return json.loads(r["request"]) if r and r["request"] else None
        except ValueError:
            return None


# ================= 给智能体用的运行时（也给 Claude 的 xuyu 工具用） =================

class Runtime:
    up_host, up_port, up_key = UP_HOST, UP_PORT, UP_KEY

    @staticmethod
    def log(msg):
        log(msg)

    @staticmethod
    def strip_hidden(s):
        return strip_hidden(s)

    @staticmethod
    def _ago(t):
        if not t:
            return "?"
        s = int(time.time() - t)
        if s < 60:
            return f"{s}秒"
        if s < 3600:
            return f"{s // 60}分{s % 60}秒"
        return f"{s // 3600}小时{s % 3600 // 60}分"

    @staticmethod
    def _steps(run_id, n):
        evs = q("SELECT type, data FROM events WHERE run_id=? AND type IN ('step','result') "
                "ORDER BY seq DESC LIMIT ?", (run_id, n * 2))
        out = []
        for e in reversed(evs):
            d = json.loads(e["data"])
            if e["type"] == "step":
                out.append(f"  · {d.get('name')} {d.get('detail') or ''}".rstrip())
            elif out:
                out[-1] += f" → {(d.get('text') or '')[:80]}"
        return out[-n:]

    def describe_tasks(self, current_run=None, brief=False):
        rows = q("""SELECT r.id, r.status, r.model, r.created_at, r.started_at, r.finished_at, r.user_text,
                    c.title FROM runs r LEFT JOIN conversations c ON c.id=r.conv_id
                    WHERE r.status IN ('running','queued') OR r.finished_at > ?
                    ORDER BY r.created_at DESC LIMIT 20""", (time.time() - 6 * 3600,))
        if brief:
            active_rows = [r for r in rows if r["status"] in ("running", "queued") and r["id"] != current_run]
            return "\n".join(f"- 「{r['title']}」{'在跑' if r['status'] == 'running' else '排队中'}，"
                             f"已 {self._ago(r['started_at'] or r['created_at'])}：{(r['user_text'] or '')[:40]}"
                             for r in active_rows)
        lines = []
        for r in rows:
            mark = "（就是你现在这条）" if r["id"] == current_run else ""
            if r["status"] == "running":
                head = f"● 在跑 {self._ago(r['started_at'] or r['created_at'])}"
            elif r["status"] == "queued":
                head = "○ 排队中"
            else:
                head = {"done": "✓ 完成", "stopped": "■ 已停止", "error": "✗ 出错"}.get(r["status"], r["status"])
                head += f"（{self._ago(r['finished_at'])}前）"
            lines.append(f"{head} 对话「{r['title']}」{mark} 模型 {r['model']}\n  用户说：{(r['user_text'] or '')[:80]}")
            if r["status"] == "running" and r["id"] != current_run:
                lines += self._steps(r["id"], 4)
        return "\n".join(lines) or "最近 6 小时没有任务。"

    def task_detail(self, key):
        key = key.strip()
        conv = q1("SELECT * FROM conversations WHERE id=?", (key,)) or \
            q1("SELECT * FROM conversations WHERE title LIKE ? ORDER BY updated_at DESC LIMIT 1", (f"%{key}%",))
        if not conv:
            return f"没找到标题包含“{key}”的对话。"
        run = q1("SELECT * FROM runs WHERE conv_id=? ORDER BY created_at DESC LIMIT 1", (conv["id"],))
        if not run:
            return f"对话「{conv['title']}」还没有任务。"
        out = [f"对话「{conv['title']}」最近一次任务：{run['status']}，模型 {run['model']}",
               f"用户说：{(run['user_text'] or '')[:300]}", "步骤："]
        out += self._steps(run["id"], 30) or ["  （还没有工具调用）"]
        msg = q1("SELECT content FROM messages WHERE id=?", (run["asst_msg_id"],))
        if msg and msg["content"]:
            out.append("回答：" + msg["content"][:1500])
        if run["error"]:
            out.append("错误：" + run["error"])
        return "\n".join(out)


RUNTIME = Runtime()
AGENTS = []
LOOP = asyncio.new_event_loop()
active = {}          # run_id -> RunContext


def agent_for(model):
    return next(a for a in AGENTS if a.handles(model))


# ================= 跑回复（都在 LOOP 线程里） =================

def history_before(conv_id, ord_):
    rows = q("SELECT role, content FROM messages WHERE conv_id=? AND ord<? AND status IN ('done','stopped') "
             "AND content != '' ORDER BY ord", (conv_id, ord_))
    return [{"role": r["role"], "content": r["content"]} for r in rows]


async def execute(run_id, resumed=False):
    from agents import Outcome
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run:
        return
    conv = q1("SELECT * FROM conversations WHERE id=?", (run["conv_id"],))
    asst = q1("SELECT ord FROM messages WHERE id=?", (run["asst_msg_id"],))
    agent = agent_for(run["model"])
    ctx = RunContext(run, conv, history_before(run["conv_id"], (asst or {"ord": 1})["ord"] - 1), agent, resumed)
    ctx.loop = LOOP
    ctx.task = asyncio.current_task()
    active[run_id] = ctx
    if not resumed:
        x("UPDATE runs SET started_at=? WHERE id=?", (time.time(), run_id))

    async def ticker():
        while True:
            await asyncio.sleep(RunContext.DELTA_FLUSH)
            ctx.flush_if_stale()
    tick = asyncio.create_task(ticker())
    try:
        if resumed and not agent.can_reattach:
            ctx.emit("note", {"text": "⚠️ 服务器上的后端重启了，这条回复被中断"})
            out = Outcome("error", "", "后端重启，回复中断了，可以再发一次")
        else:
            if resumed:
                ctx.emit("meta", {"text": "🔗 后端重启，重新接上任务"})
            out = await asyncio.wait_for(agent.run(ctx), MAX_RUNTIME)
    except asyncio.CancelledError:
        out = Outcome("stopped", ctx.partial_text())
    except asyncio.TimeoutError:
        out = Outcome("error", ctx.partial_text(), f"超过最长运行时间 {MAX_RUNTIME // 60} 分钟")
    except Exception as e:
        log(traceback.format_exc())
        out = Outcome("error", ctx.partial_text(), str(e) or type(e).__name__)
    finally:
        tick.cancel()
        ctx.flush()
    if ctx.stop_requested and out.status == "error":
        out.status = "stopped"
    finish(ctx, out)


def finish(ctx, out):
    run_id = ctx.run_id
    active.pop(run_id, None)
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run:      # 对话在运行中被删了
        ctx.closed = True
        x("DELETE FROM events WHERE run_id=?", (run_id,))
        return
    content = strip_hidden(out.content or "").strip()
    if not content and out.status == "stopped":
        content = "（已停止）"
    if content:
        ctx.emit("content", {"text": content})
    ctx.closed = True
    now = time.time()
    with db_lock:
        db.execute("UPDATE runs SET status=?, error=?, finished_at=? WHERE id=?", (out.status, out.error, now, run_id))
        db.execute("UPDATE messages SET content=?, status=? WHERE id=?", (content, out.status, run["asst_msg_id"]))
        db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now, run["conv_id"]))
    add_event(run_id, "end", {"status": out.status, "error": out.error})
    start_next(run["conv_id"])


def start_next(conv_id):
    """这个对话里还有排队的消息就接着跑。"""
    nxt = q1("SELECT id FROM runs WHERE conv_id=? AND status='queued' ORDER BY created_at LIMIT 1", (conv_id,))
    if nxt and not q1("SELECT id FROM runs WHERE conv_id=? AND status='running'", (conv_id,)):
        with db_lock:
            db.execute("UPDATE runs SET status='running' WHERE id=?", (nxt["id"],))
            db.execute("UPDATE messages SET status='running' WHERE run_id=?", (nxt["id"],))
        LOOP.create_task(execute(nxt["id"]))


async def request_stop(run_id):
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run:
        return
    if run["status"] == "queued":
        with db_lock:
            db.execute("UPDATE runs SET status='stopped', finished_at=? WHERE id=?", (time.time(), run_id))
            db.execute("UPDATE messages SET status='stopped', content='（已取消）' WHERE id=?", (run["asst_msg_id"],))
        add_event(run_id, "content", {"text": "（已取消）"})
        add_event(run_id, "end", {"status": "stopped", "error": None})
        return
    ctx = active.get(run_id)
    if not ctx or ctx.stop_requested:
        return
    ctx.stop_requested = True
    ctx.emit("note", {"text": "🛑 正在停止…"})

    async def force():
        await asyncio.sleep(FORCE_STOP_AFTER)
        if active.get(run_id) is ctx and ctx.task:
            ctx.task.cancel()
    LOOP.create_task(force())
    try:
        await agent_for(ctx.model).stop(ctx)
    except Exception:
        log(traceback.format_exc())


def submit(coro):
    return asyncio.run_coroutine_threadsafe(coro, LOOP)


def resume_unfinished():
    for r in q("SELECT id FROM runs WHERE status='running'"):
        submit(execute(r["id"], resumed=True))
    for c in q("SELECT DISTINCT conv_id FROM runs WHERE status='queued'"):
        LOOP.call_soon_threadsafe(start_next, c["conv_id"])


# ================= 对话 =================

def conv_title(text):
    return " ".join(text.split())[:24] or "新对话"


def message_out(m):
    out = {k: m[k] for k in ("id", "role", "content", "status", "model", "run_id", "created_at")}
    if m["role"] == "assistant" and m["run_id"]:
        out["events"] = load_events(m["run_id"])
    return out


def create_message(conv_id, body):
    text = str(body.get("text") or "").strip()
    model = str(body.get("model") or "").strip()
    system = str(body.get("system") or "").strip()
    if not text:
        return 400, {"error": {"message": "消息是空的。"}}
    if not model:
        return 400, {"error": {"message": "还没选模型。"}}
    now = time.time()
    with db_lock:
        conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        if not conv:
            db.execute("INSERT INTO conversations(id, title, model, created_at, updated_at) VALUES(?,?,?,?,?)",
                       (conv_id, conv_title(text), model, now, now))
        else:
            db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))
        busy = q1("SELECT id FROM runs WHERE conv_id=? AND status IN ('running','queued')", (conv_id,))
        status = "queued" if busy else "running"
        n = q1("SELECT COALESCE(MAX(ord), 0) AS n FROM messages WHERE conv_id=?", (conv_id,))["n"]
        user_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        db.execute("INSERT INTO messages VALUES(?,?,?,?,?,?,?,?,?)",
                   (user_id, conv_id, n + 1, "user", text, "done", model, None, now))
        db.execute("INSERT INTO messages VALUES(?,?,?,?,?,?,?,?,?)",
                   (asst_id, conv_id, n + 2, "assistant", "", status, model, run_id, now))
        db.execute("INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, "
                   "finished_at, user_text, system) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                   (run_id, conv_id, asst_id, model, None, status, None, now, None, text, system))
        conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        user_m = q1("SELECT * FROM messages WHERE id=?", (user_id,))
        asst_m = q1("SELECT * FROM messages WHERE id=?", (asst_id,))
    if status == "queued":
        add_event(run_id, "note", {"text": "⏳ 等上一条回复完成后接着处理"})
    else:
        submit(execute(run_id))
    return 200, {"conversation": conv, "user_message": message_out(user_m),
                 "assistant_message": message_out(asst_m), "run_id": run_id}


def list_conversations():
    rows = q("""SELECT c.*,
                (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status IN ('running','queued')) AS running,
                (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.content != '' ORDER BY ord DESC LIMIT 1) AS preview
                FROM conversations c ORDER BY updated_at DESC LIMIT 500""")
    for r in rows:
        r["running"] = bool(r["running"])
        r["preview"] = (r["preview"] or "")[:120]
    return rows


def get_conversation(conv_id):
    conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
    if not conv:
        return None
    msgs = q("SELECT * FROM messages WHERE conv_id=? ORDER BY ord", (conv_id,))
    return {"conversation": conv, "messages": [message_out(m) for m in msgs]}


async def _stop_deleted(ctx):
    ctx.stop_requested = True
    try:
        await agent_for(ctx.model).stop(ctx)
    finally:
        await asyncio.sleep(FORCE_STOP_AFTER)
        if ctx.task and not ctx.task.done():
            ctx.task.cancel()


def delete_conversation(conv_id):
    runs = q("SELECT id, status FROM runs WHERE conv_id=?", (conv_id,))
    with db_lock:
        for r in runs:
            db.execute("DELETE FROM events WHERE run_id=?", (r["id"],))
        db.execute("DELETE FROM runs WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM messages WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM agent_state WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM conversations WHERE id=?", (conv_id,))
    for r in runs:     # 还在跑的停掉（行已删，结束时不会再写回）
        ctx = active.get(r["id"])
        if ctx:
            submit(_stop_deleted(ctx))


# ================= HTTP =================

ID_RE = r"([A-Za-z0-9-]{8,64})"
ROUTES = [
    ("GET", re.compile(r"^/v2/models$"), "models"),
    ("GET", re.compile(r"^/v2/conversations$"), "list"),
    ("GET", re.compile(rf"^/v2/conversations/{ID_RE}$"), "get"),
    ("PATCH", re.compile(rf"^/v2/conversations/{ID_RE}$"), "rename"),
    ("DELETE", re.compile(rf"^/v2/conversations/{ID_RE}$"), "delete"),
    ("POST", re.compile(rf"^/v2/conversations/{ID_RE}/messages$"), "send"),
    ("GET", re.compile(rf"^/v2/runs/{ID_RE}/events$"), "events"),
    ("POST", re.compile(rf"^/v2/runs/{ID_RE}/stop$"), "stop"),
]


def upstream_conn(timeout):
    return http.client.HTTPConnection(UP_HOST, UP_PORT, timeout=timeout)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "xuyu-backend"

    def log_message(self, fmt, *args):  # 不记录请求内容
        pass

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(body)

    def _err(self, code, message):
        self._send(code, {"error": {"message": message}})

    def _authorized(self):
        got = self.headers.get("Authorization", "")
        if got.lower().startswith("bearer "):
            got = got[7:].strip()
        return hmac.compare_digest(got.encode(), ACCESS.encode())

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return {}
        if n > MAX_BODY:
            raise ValueError("请求内容太大。")
        return json.loads(self.rfile.read(n) or b"{}")

    def _chunk(self, data: bytes):
        self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
        self.wfile.flush()

    def _handle(self, method):
        url = urlsplit(self.path)
        path = url.path
        if path == "/health":
            return self._send(200, {"ok": True})
        if path.startswith("/v1/"):
            if (method, path) not in V1_ALLOWED:
                return self._err(404, "没有这个接口。")
            if not self._authorized():
                return self._err(401, "访问密码不对，请到设置里重新填写。")
            return self._proxy_v1(method, path)
        for m, rx, name in ROUTES:
            mt = rx.match(path)
            if m == method and mt:
                if not self._authorized():
                    return self._err(401, "访问密码不对，请到设置里重新填写。")
                try:
                    return getattr(self, "r_" + name)(*mt.groups(), query=parse_qs(url.query))
                except (BrokenPipeError, ConnectionResetError):
                    return
                except ValueError as e:
                    return self._err(400, str(e) or "请求格式不对。")
                except Exception as e:
                    log(traceback.format_exc())
                    return self._err(500, f"后端出错：{type(e).__name__}")
        return self._err(404, "没有这个接口。")

    # ---- v2 ----

    def r_models(self, query):
        """模型列表：先是 Claude Agent SDK 能用的上游模型（默认的排第一），
        再是 agent-bridge 里的其他智能体（它的 claude-code 已由 SDK 代替，不再列出）。"""
        out = []
        for a in AGENTS:
            choices = getattr(a, "model_choices", None)
            if choices:
                out += choices()
        try:
            conn = upstream_conn(30)
            try:
                conn.request("GET", "/v1/models", headers={"Authorization": f"Bearer {UP_KEY}"})
                resp = conn.getresponse()
                data = resp.read()
            finally:
                conn.close()
            if resp.status == 200:
                for m in json.loads(data).get("data", []):
                    i = m.get("id")
                    if i and agent_for(i).id == "bridge":
                        out.append({"id": i, "label": i, "agent": "bridge", "group": "其他智能体",
                                    "default": False})
        except OSError:
            pass
        if not out:
            return self._err(502, "读不到模型列表。")
        self._send(200, {"data": out})

    def r_list(self, query):
        self._send(200, {"data": list_conversations()})

    def r_get(self, conv_id, query):
        out = get_conversation(conv_id)
        if not out:
            return self._err(404, "没有这个对话。")
        self._send(200, out)

    def r_rename(self, conv_id, query):
        title = str(self._body().get("title") or "").strip()[:60] or "新对话"
        x("UPDATE conversations SET title=? WHERE id=?", (title, conv_id))
        self._send(200, {"ok": True, "title": title})

    def r_delete(self, conv_id, query):
        delete_conversation(conv_id)
        self._send(200, {"ok": True})

    def r_send(self, conv_id, query):
        code, obj = create_message(conv_id, self._body())
        self._send(code, obj)

    def r_stop(self, run_id, query):
        submit(request_stop(run_id))
        self._send(200, {"ok": True})

    def r_events(self, run_id, query):
        if not q1("SELECT id FROM runs WHERE id=?", (run_id,)):
            return self._err(404, "没有这条回复。")
        try:
            after = int((query.get("after") or ["0"])[0])
        except ValueError:
            after = 0
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self._chunk(b": ok\n\n")
        last_ping = time.monotonic()
        while True:
            with changed:
                seen = gen[0]
            evs = q("SELECT seq, type, data FROM events WHERE run_id=? AND seq>? ORDER BY seq LIMIT 500",
                    (run_id, after))
            if evs:
                out = []
                for e in evs:
                    payload = json.dumps({"seq": e["seq"], "type": e["type"], "data": json.loads(e["data"])},
                                         ensure_ascii=False)
                    out.append(f"id: {e['seq']}\ndata: {payload}\n\n")
                    after = e["seq"]
                    if e["type"] == "end":
                        self._chunk("".join(out).encode())
                        self._chunk(b"")
                        return
                self._chunk("".join(out).encode())
                continue
            status = (q1("SELECT status FROM runs WHERE id=?", (run_id,)) or {}).get("status")
            if status not in ("running", "queued"):
                if q1("SELECT seq FROM events WHERE run_id=? AND seq>? LIMIT 1", (run_id, after)):
                    continue
                end = {"seq": after, "type": "end", "data": {"status": status}}
                self._chunk(f"data: {json.dumps(end)}\n\n".encode())
                self._chunk(b"")
                return
            with changed:
                if gen[0] == seen:
                    changed.wait(15)
            if time.monotonic() - last_ping > 14:
                self._chunk(b": ping\n\n")
                last_ping = time.monotonic()

    # ---- v1 ----

    def _proxy_v1(self, method, path):
        body = None
        if method == "POST":
            n = int(self.headers.get("Content-Length") or 0)
            if n <= 0 or n > MAX_BODY:
                return self._err(400, "请求内容为空或太大。")
            body = self.rfile.read(n)
        conn = upstream_conn(3600)
        try:
            headers = {"Authorization": f"Bearer {UP_KEY}", "Accept": self.headers.get("Accept", "*/*")}
            if body is not None:
                headers["Content-Type"] = "application/json"
            conn.request(method, path, body=body, headers=headers)
            resp = conn.getresponse()
            self.send_response(resp.status)
            self.send_header("Content-Type", resp.getheader("Content-Type", "application/json"))
            self.send_header("Cache-Control", "no-cache")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            while True:
                chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(4096)
                if not chunk:
                    break
                self._chunk(chunk)
            self._chunk(b"")
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:
            try:
                self._err(502, f"后端连不上模型接口：{type(e).__name__}")
            except Exception:
                pass
        finally:
            conn.close()

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PATCH(self):
        self._handle("PATCH")

    def do_DELETE(self):
        self._handle("DELETE")


if __name__ == "__main__":
    from agents import build_agents
    db_init()
    AGENTS.extend(build_agents(RUNTIME))
    log("智能体：" + "、".join(a.id for a in AGENTS))
    threading.Thread(target=LOOP.run_forever, daemon=True, name="agents").start()
    resume_unfinished()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(LISTEN, Handler).serve_forever()
