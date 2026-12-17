"""通过本机 agent-bridge（OpenAI 兼容接口）跑的智能体：atomic-agent、agy-agent 等。

agent-bridge 按 session_id 续接各智能体自己的会话；进度写在 reasoning_content 里，
这里按开头的符号拆成结构化事件。后端重启后，用同样的请求再发一次就能接上原任务。
"""
import asyncio
import http.client
import json
import re

from . import Agent, Outcome

_TOOL = re.compile(r"^🛠️?\s*\*\*(.+?)\*\*\s*(.*)$", re.S)
_WORKER = re.compile(r"^👷\s*\*\*(.+?)\*\*\s*(.*)$", re.S)
_META_START = ("🆕", "🔄", "🔗", "📥")
HISTORY_CHARS = 60000
STOP_GRACE = 20


def _unquote(s):
    s = s.strip()
    if len(s) >= 2 and s[0] == "`" and s[-1] == "`":
        s = s[1:-1]
    return s.strip()


def parse_reasoning(chunk):
    t = chunk.strip()
    if not t:
        return None
    m = _TOOL.match(t) or _WORKER.match(t)
    if m:
        detail = _unquote(m.group(2))
        return "step", {"id": None, "name": m.group(1).strip(), "detail": detail[:300], "input": detail,
                        "sub": t.startswith("👷")}
    if t.startswith("↳"):
        body = t[1:].strip()
        if body.startswith("📤"):
            body = body[1:].strip()
        return "result", {"id": None, "text": _unquote(body), "error": False}
    if t.startswith("💬"):
        return "text", {"text": t[1:].strip()}
    if t.startswith(_META_START) or "| 耗时" in t or "工作目录" in t:
        return "meta", {"text": t}
    if t[0] in "📝⏳⚠❌🛑⏱":
        return "note", {"text": t}
    return "thinking", {"text": chunk}


class BridgeAgent(Agent):
    id = "bridge"
    can_reattach = True

    def __init__(self, runtime):
        self.rt = runtime
        self.conns = {}

    def handles(self, model):
        return True

    def _conn(self, timeout):
        return http.client.HTTPConnection(self.rt.up_host, self.rt.up_port, timeout=timeout)

    def _headers(self, stream):
        h = {"Authorization": f"Bearer {self.rt.up_key}", "Content-Type": "application/json"}
        if stream:
            h["Accept"] = "text/event-stream"
        return h

    def build_request(self, ctx):
        msgs = []
        if ctx.system:
            msgs.append({"role": "system", "content": ctx.system})
        if ctx.history and not ctx.state.get("used"):
            # 这个智能体还没参与过这个对话：把之前的内容一起发过去
            hist, total = [], 0
            for m in reversed(ctx.history):
                total += len(m["content"])
                if total > HISTORY_CHARS:
                    break
                hist.append(m)
            msgs += list(reversed(hist))
        msgs.append({"role": "user", "content": ctx.text})
        return {"model": ctx.model, "stream": True, "session_id": ctx.conv_id, "messages": msgs}

    async def run(self, ctx):
        req = ctx.saved_request() if ctx.resumed else None
        if not req:
            req = self.build_request(ctx)
            ctx.save_request(req)
        ctx.save_state({**ctx.state, "used": True})
        return await asyncio.to_thread(self._run_blocking, ctx, req)

    def _run_blocking(self, ctx, req):
        parts = []
        conn = self._conn(900)
        self.conns[ctx.run_id] = conn
        try:
            conn.request("POST", "/v1/chat/completions", body=json.dumps(req).encode(), headers=self._headers(True))
            resp = conn.getresponse()
            if resp.status != 200:
                body = resp.read(8000).decode("utf-8", "replace")
                try:
                    j = json.loads(body)
                    msg = j.get("detail") or j["error"]["message"]
                except Exception:
                    msg = body[:300]
                return Outcome("error", "", f"模型接口返回 {resp.status}：{msg}")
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
                delta = ((obj.get("choices") or [{}])[0]).get("delta") or {}
                r = delta.get("reasoning_content") or delta.get("reasoning")
                if r:
                    ev = parse_reasoning(r)
                    if ev:
                        ctx.emit_threadsafe(*ev)
                if delta.get("content"):
                    parts.append(delta["content"])
            content = self.rt.strip_hidden("".join(parts)).strip()
            return Outcome("stopped" if ctx.stop_requested else "done", content)
        except Exception as e:
            if ctx.stop_requested:
                return Outcome("stopped", self.rt.strip_hidden("".join(parts)).strip())
            return Outcome("error", "", str(e) or type(e).__name__)
        finally:
            self.conns.pop(ctx.run_id, None)
            try:
                conn.close()
            except Exception:
                pass

    async def stop(self, ctx):
        req = ctx.saved_request() or self.build_request(ctx)
        stop_req = {"model": req["model"], "stream": False, "session_id": req["session_id"],
                    "messages": req["messages"] + [{"role": "user", "content": "/stop"}]}

        def send():
            try:
                c = self._conn(30)
                c.request("POST", "/v1/chat/completions", body=json.dumps(stop_req).encode(),
                          headers=self._headers(False))
                c.getresponse().read()
                c.close()
            except Exception:
                pass
        await asyncio.to_thread(send)
        await asyncio.sleep(STOP_GRACE)
        c = self.conns.get(ctx.run_id)      # 上游还没结束：直接断开
        if c is not None:
            try:
                c.sock and c.sock.shutdown(2)
            except Exception:
                pass
