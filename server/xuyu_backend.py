#!/usr/bin/env python3
"""絮语后端：App 只连这里，接口密钥留在服务器上。

- 监听 127.0.0.1:8095，nginx 把 https://rakazo.laiapi.cn:8443/xuyu/api/ 转到这里
- App 用访问密码（XUYU_ACCESS_CODE）认证；上游是本机的 agent-bridge（127.0.0.1:8000），
  用它自己的 AGENT_API_KEY，由 systemd 从 agent-bridge 的 .env 注入，不另存一份

v1（旧版 App 用）：原样转发 GET /v1/models、POST /v1/chat/completions。

v2（新版 App 用）：对话和回复都存在服务器上，回复在后台跑，和手机的连接无关。
  GET    /v2/models
  GET    /v2/conversations                       对话列表
  GET    /v2/conversations/{id}                  对话详情（消息 + 每条回复的过程事件）
  PATCH  /v2/conversations/{id}                  改标题 {"title"}
  DELETE /v2/conversations/{id}
  POST   /v2/conversations/{id}/messages         发消息 {"text","model","system"?}，对话不存在就新建
  GET    /v2/runs/{id}/events?after=N            SSE：从第 N 个事件之后回放，再实时跟随，结束时发 end
  POST   /v2/runs/{id}/stop                      停止（让 agent-bridge 真的终止任务）

每次回复按对话 ID 作为 session_id 交给 agent-bridge，由它续接各个智能体自己的会话；
agent-bridge 在思考过程里给出的工具调用等进度，这里拆成结构化事件存进 SQLite。
"""
import hmac
import http.client
import json
import os
import re
import sqlite3
import threading
import time
import unicodedata
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

LISTEN = ("127.0.0.1", int(os.getenv("XUYU_PORT", "8095")))
UP_HOST = os.getenv("XUYU_UPSTREAM_HOST", "127.0.0.1")
UP_PORT = int(os.getenv("XUYU_UPSTREAM_PORT", "8000"))
UP_KEY = os.environ["AGENT_API_KEY"]
ACCESS = os.environ["XUYU_ACCESS_CODE"].strip()
DB_PATH = os.getenv("XUYU_DB", "/var/lib/xuyu/xuyu.db")
V1_ALLOWED = {("GET", "/v1/models"), ("POST", "/v1/chat/completions")}
MAX_BODY = 20 * 1024 * 1024
STOP_GRACE = 20          # 请求停止后最多等这么久，上游还不结束就直接断开
HISTORY_CHARS = 60000    # 换了智能体时补发历史的总字数上限

# ================= 数据库 =================

db_lock = threading.RLock()
db = None
changed = threading.Condition()     # 有新事件或回复结束时通知等待中的 SSE
gen = [0]                           # 每次通知加一，SSE 用它判断等待期间有没有新东西
upstreams = {}                      # run_id -> 正在读的上游连接（停止时用来强制断开）
stopping = set()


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
    """)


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
        row = db.execute("SELECT COALESCE(MAX(seq), 0) FROM events WHERE run_id=?", (run_id,)).fetchone()
        seq = row[0] + 1
        db.execute("INSERT INTO events(run_id, seq, type, data) VALUES(?,?,?,?)",
                   (run_id, seq, typ, json.dumps(data, ensure_ascii=False)))
    notify()
    return seq


def strip_hidden(s):
    """去掉 agent-bridge 嵌在回复里的零宽令牌（这里按对话 ID 续接，不需要它们）。"""
    return "".join(ch for ch in s if unicodedata.category(ch) != "Cf" or ch == "\u200d")


# ================= 把 agent-bridge 的进度文字拆成事件 =================

_TOOL = re.compile(r"^🛠️?\s*\*\*(.+?)\*\*\s*(.*)$", re.S)
_WORKER = re.compile(r"^👷\s*\*\*(.+?)\*\*\s*(.*)$", re.S)
_META_START = ("🆕", "🔄", "🔗", "📥")


def _unquote(s):
    s = s.strip()
    if len(s) >= 2 and s[0] == "`" and s[-1] == "`":
        s = s[1:-1]
    return s.strip()


def parse_reasoning(chunk):
    """agent-bridge 每次推一段完整的进度（一次 emit），按开头的符号分类。"""
    s = chunk.strip("\n")
    t = s.strip()
    if not t:
        return None
    m = _TOOL.match(t)
    if m:
        return "step", {"name": m.group(1).strip(), "detail": _unquote(m.group(2))}
    m = _WORKER.match(t)
    if m:
        return "step", {"name": m.group(1).strip(), "detail": _unquote(m.group(2)), "kind": "worker"}
    if t.startswith("↳"):
        body = t[1:].strip()
        if body.startswith("📤"):
            body = body[1:].strip()
        return "result", {"text": _unquote(body)}
    if t.startswith("💬"):
        return "text", {"text": t[1:].strip()}
    if t.startswith(_META_START) or "| 耗时" in t or "工作目录" in t:
        return "meta", {"text": t}
    if t[0] in "📝⏳⚠❌🛑⏱":
        return "note", {"text": t}
    return "thinking", {"text": chunk}


# ================= 后台跑一次回复 =================

def upstream_conn(timeout=900):
    return http.client.HTTPConnection(UP_HOST, UP_PORT, timeout=timeout)


def up_headers(stream=True):
    h = {"Authorization": f"Bearer {UP_KEY}", "Content-Type": "application/json"}
    if stream:
        h["Accept"] = "text/event-stream"
    return h


def run_worker(run_id):
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run:
        return
    req = json.loads(run["request"])
    parts, status, error = [], "done", None
    conn = upstream_conn()
    upstreams[run_id] = conn
    try:
        conn.request("POST", "/v1/chat/completions", body=json.dumps(req).encode(), headers=up_headers())
        resp = conn.getresponse()
        if resp.status != 200:
            body = resp.read(8000).decode("utf-8", "replace")
            try:
                msg = json.loads(body).get("detail") or json.loads(body)["error"]["message"]
            except Exception:
                msg = body[:300]
            raise RuntimeError(f"模型接口返回 {resp.status}：{msg}")
        while True:
            raw = resp.readline()
            if not raw:
                break
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            try:
                obj = json.loads(data)
            except ValueError:
                continue
            ch = (obj.get("choices") or [{}])[0]
            delta = ch.get("delta") or {}
            r = delta.get("reasoning_content") or delta.get("reasoning")
            if r:
                ev = parse_reasoning(r)
                if ev:
                    add_event(run_id, *ev)
            c = delta.get("content")
            if c:
                parts.append(c)
        if run_id in stopping:
            status = "stopped"
    except Exception as e:
        if run_id in stopping:
            status = "stopped"
        else:
            status, error = "error", (str(e) or type(e).__name__)
    finally:
        upstreams.pop(run_id, None)
        try:
            conn.close()
        except Exception:
            pass

    content = strip_hidden("".join(parts)).strip()
    if not content and status == "stopped":
        content = "（已停止）"
    if content:
        add_event(run_id, "content", {"text": content})
    now = time.time()
    if not q1("SELECT id FROM runs WHERE id=?", (run_id,)):   # 对话在运行中被删了
        x("DELETE FROM events WHERE run_id=?", (run_id,))
        stopping.discard(run_id)
        return
    with db_lock:
        db.execute("UPDATE runs SET status=?, error=?, finished_at=? WHERE id=?", (status, error, now, run_id))
        db.execute("UPDATE messages SET content=?, status=? WHERE id=?",
                   (content, status if not error else "error", run["asst_msg_id"]))
        db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now, run["conv_id"]))
    add_event(run_id, "end", {"status": status, "error": error})
    stopping.discard(run_id)


def start_run(run_id):
    threading.Thread(target=run_worker, args=(run_id,), daemon=True, name=f"run-{run_id[:8]}").start()


def stop_run(run_id):
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run or run["status"] != "running" or run_id in stopping:
        return
    stopping.add(run_id)
    add_event(run_id, "note", {"text": "🛑 正在停止…"})
    req = json.loads(run["request"])
    stop_req = {"model": req["model"], "stream": False, "session_id": req["session_id"],
                "messages": [m for m in req["messages"] if m.get("role") != "system"]
                + [{"role": "user", "content": "/stop"}]}
    try:
        conn = upstream_conn(timeout=30)
        conn.request("POST", "/v1/chat/completions", body=json.dumps(stop_req).encode(), headers=up_headers(False))
        conn.getresponse().read()
        conn.close()
    except Exception:
        pass

    def force():
        time.sleep(STOP_GRACE)
        c = upstreams.get(run_id)
        if c is not None:
            try:
                c.sock and c.sock.shutdown(2)
            except Exception:
                pass
            try:
                c.close()
            except Exception:
                pass
    threading.Thread(target=force, daemon=True).start()


def resume_unfinished():
    """服务重启时还在跑的回复：用同样的请求重新接上 agent-bridge 里的任务。"""
    for r in q("SELECT id FROM runs WHERE status='running'"):
        add_event(r["id"], "meta", {"text": "🔗 后端重启，重新接上任务"})
        start_run(r["id"])


# ================= 对话 =================

def conv_title(text):
    one = " ".join(text.split())
    return one[:24] or "新对话"


def message_out(m):
    out = {k: m[k] for k in ("id", "role", "content", "status", "model", "run_id", "created_at")}
    if m["role"] == "assistant" and m["run_id"]:
        evs = q("SELECT seq, type, data FROM events WHERE run_id=? ORDER BY seq", (m["run_id"],))
        out["events"] = [{"seq": e["seq"], "type": e["type"], "data": json.loads(e["data"])} for e in evs]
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
        if conv and q1("SELECT id FROM runs WHERE conv_id=? AND status='running'", (conv_id,)):
            return 409, {"error": {"message": "上一条回复还在进行，可以先停止它。"}}
        if not conv:
            db.execute("INSERT INTO conversations(id, title, model, created_at, updated_at) VALUES(?,?,?,?,?)",
                       (conv_id, conv_title(text), model, now, now))
        else:
            db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))
        prev = q("SELECT role, content FROM messages WHERE conv_id=? AND status IN ('done','stopped') "
                 "AND content != '' ORDER BY ord", (conv_id,))
        used = q1("SELECT 1 AS x FROM runs WHERE conv_id=? AND model=? AND status != 'error'", (conv_id, model))
        n = (q1("SELECT COALESCE(MAX(ord), 0) AS n FROM messages WHERE conv_id=?", (conv_id,)) or {"n": 0})["n"]

        msgs = []
        if system:
            msgs.append({"role": "system", "content": system})
        if prev and not used:
            # 这个智能体还没参与过这个对话：把之前的内容一起发过去，让它接得上
            hist, total = [], 0
            for m in reversed(prev):
                total += len(m["content"])
                if total > HISTORY_CHARS:
                    break
                hist.append({"role": m["role"], "content": m["content"]})
            msgs += list(reversed(hist))
        msgs.append({"role": "user", "content": text})
        req = {"model": model, "stream": True, "session_id": conv_id, "messages": msgs}

        user_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        db.execute("INSERT INTO messages VALUES(?,?,?,?,?,?,?,?,?)",
                   (user_id, conv_id, n + 1, "user", text, "done", model, None, now))
        db.execute("INSERT INTO messages VALUES(?,?,?,?,?,?,?,?,?)",
                   (asst_id, conv_id, n + 2, "assistant", "", "running", model, run_id, now))
        db.execute("INSERT INTO runs VALUES(?,?,?,?,?,?,?,?,?)",
                   (run_id, conv_id, asst_id, model, json.dumps(req, ensure_ascii=False), "running", None, now, None))
        conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        user_m = q1("SELECT * FROM messages WHERE id=?", (user_id,))
        asst_m = q1("SELECT * FROM messages WHERE id=?", (asst_id,))
    start_run(run_id)
    return 200, {"conversation": conv, "user_message": message_out(user_m),
                 "assistant_message": message_out(asst_m), "run_id": run_id}


def list_conversations():
    rows = q("""SELECT c.*, (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status='running') AS running,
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


def delete_conversation(conv_id):
    for r in q("SELECT id FROM runs WHERE conv_id=? AND status='running'", (conv_id,)):
        stop_run(r["id"])
    with db_lock:
        runs = [r["id"] for r in q("SELECT id FROM runs WHERE conv_id=?", (conv_id,))]
        for rid in runs:
            db.execute("DELETE FROM events WHERE run_id=?", (rid,))
        db.execute("DELETE FROM runs WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM messages WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM conversations WHERE id=?", (conv_id,))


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
                    return self._err(500, f"后端出错：{type(e).__name__}")
        return self._err(404, "没有这个接口。")

    # ---- v2 ----

    def r_models(self, query):
        conn = upstream_conn(timeout=30)
        try:
            conn.request("GET", "/v1/models", headers=up_headers(False))
            resp = conn.getresponse()
            data = resp.read()
        finally:
            conn.close()
        if resp.status != 200:
            return self._err(502, f"模型接口返回 {resp.status}")
        ids = [m.get("id") for m in json.loads(data).get("data", []) if m.get("id")]
        self._send(200, {"data": [{"id": i} for i in ids]})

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
        threading.Thread(target=stop_run, args=(run_id,), daemon=True).start()
        self._send(200, {"ok": True})

    def r_events(self, run_id, query):
        run = q1("SELECT id FROM runs WHERE id=?", (run_id,))
        if not run:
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
            for e in evs:
                payload = json.dumps({"seq": e["seq"], "type": e["type"], "data": json.loads(e["data"])},
                                     ensure_ascii=False)
                self._chunk(f"id: {e['seq']}\ndata: {payload}\n\n".encode())
                after = e["seq"]
                if e["type"] == "end":
                    self._chunk(b"")  # 结束
                    return
            if evs:
                continue
            status = (q1("SELECT status FROM runs WHERE id=?", (run_id,)) or {}).get("status")
            if status != "running":
                # 结束前可能刚好又写进了事件，再查一遍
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
        conn = upstream_conn(timeout=3600)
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
    db_init()
    resume_unfinished()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(LISTEN, Handler).serve_forever()
