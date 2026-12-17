"""用 Claude Agent SDK 直接驱动 Claude Code。

每个对话记住自己的 Claude 会话 ID，下一条消息 resume 接着聊。
SDK 给的是结构化消息：逐字的文字和思考、工具调用、工具结果、最终结果，
停止用 SDK 自带的 interrupt()。另外挂一个进程内的 MCP 服务 xuyu，
让 Claude 能查看絮语里正在跑的其他任务。
"""
import asyncio
import json
import os
import re
import sqlite3
import time
import urllib.request

from claude_agent_sdk import (AssistantMessage, ClaudeAgentOptions, ClaudeSDKClient, ResultMessage,
                              StreamEvent, SystemMessage, TextBlock, ThinkingBlock, ToolResultBlock,
                              ToolUseBlock, UserMessage, create_sdk_mcp_server, tool)

from . import Agent, Outcome

WORKDIR = os.getenv("CLAUDE_WORKDIR") or os.path.expanduser("~")
MAX_CONCURRENT = int(os.getenv("XUYU_CLAUDE_MAX", "2"))     # 4G 内存的服务器，同时最多跑两个
EFFORT = os.getenv("XUYU_CLAUDE_EFFORT", "high")
BRIDGE_DB = os.getenv("XUYU_BRIDGE_DB", "/home/ubuntu/agent-bridge/sessions.sqlite")
HISTORY_CHARS = 60000

# 每个工具调用在列表里显示哪一项
PRIMARY = {"Bash": "command", "Read": "file_path", "Write": "file_path", "Edit": "file_path",
           "MultiEdit": "file_path", "NotebookEdit": "notebook_path", "Grep": "pattern", "Glob": "pattern",
           "WebSearch": "query", "WebFetch": "url", "Task": "description", "Agent": "description",
           "Skill": "skill"}


def claude_model():
    """和 agent-bridge 控制页面设的 Claude Code 模型保持一致；读不到就用 .env 的 ANTHROPIC_MODEL。"""
    try:
        c = sqlite3.connect(f"file:{BRIDGE_DB}?mode=ro", uri=True, timeout=2)
        row = c.execute("SELECT v FROM settings WHERE k='claude_model'").fetchone()
        c.close()
        if row and row[0]:
            return row[0]
    except Exception:
        pass
    return os.getenv("ANTHROPIC_MODEL")


PREFIX = "claude-agent/"      # App 里的模型名：claude-agent/<Modelflare 上的模型>
_models_cache = {"at": 0.0, "list": []}
# 上游列表里画图、做视频的模型不能当 Claude Code 的大脑，不列出来
NOT_CHAT = re.compile(r"image|banana|video|[itr]2v|kling|seedance|^wan\d|happyhorse|auto-review|embed|tts|whisper",
                      re.I)


def upstream_models():
    """Claude Code 用的上游（ANTHROPIC_BASE_URL，现在是 Modelflare）有哪些模型。10 分钟缓存一次。"""
    if time.time() - _models_cache["at"] < 600 and _models_cache["list"]:
        return _models_cache["list"]
    base = (os.getenv("ANTHROPIC_BASE_URL") or "https://api.anthropic.com").rstrip("/")
    token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    ids = []
    try:
        req = urllib.request.Request(base + "/v1/models?limit=1000", headers={
            "x-api-key": token, "Authorization": f"Bearer {token}", "anthropic-version": "2023-06-01",
            "User-Agent": "xuyu-backend"})
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.loads(r.read())
        ids = [m.get("id") for m in data.get("data", []) if isinstance(m, dict) and m.get("id")]
        ids = [i for i in ids if not NOT_CHAT.search(i)]
    except Exception as e:
        print(f"[claude-sdk] 读取上游模型列表失败：{type(e).__name__}", flush=True)
    if ids:
        _models_cache.update(at=time.time(), list=ids)
    return ids


def model_choices():
    """给 App 的模型列表：现在默认用的模型排第一，后面是上游的其他模型。"""
    default = claude_model()
    ids = upstream_models()
    rest = [m for m in ids if m != default]
    rest.sort(key=lambda m: (not m.startswith("claude"), m))     # Claude 的模型排在前面
    ordered = ([default] if default else []) + rest
    host = (os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
    group = "Claude Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
    return [{"id": PREFIX + m, "label": m, "agent": "claude-sdk", "group": group,
             "default": m == default} for m in ordered]


def short(s, n):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def tool_detail(name, inp):
    if not isinstance(inp, dict):
        return short(inp, 200)
    key = PRIMARY.get(name)
    if key and inp.get(key):
        return short(inp[key], 200)
    if name == "TodoWrite" and isinstance(inp.get("todos"), list):
        todos = inp["todos"]
        done = sum(1 for t in todos if isinstance(t, dict) and t.get("status") == "completed")
        return f"{done}/{len(todos)} 项完成"
    for v in inp.values():
        if isinstance(v, str) and v:
            return short(v, 200)
    return ""


def result_text(content):
    if content is None:
        return ""
    if isinstance(content, str):
        return content
    out = []
    for c in content:
        if isinstance(c, dict):
            if c.get("type") == "text":
                out.append(c.get("text", ""))
            elif c.get("type") == "image":
                out.append("[图片]")
        else:
            out.append(str(c))
    return "\n".join(out)


class ClaudeSDKAgent(Agent):
    id = "claude-sdk"
    can_reattach = False

    def __init__(self, runtime):
        self.rt = runtime
        self.sem = None
        self.clients = {}

    def model_choices(self):
        return model_choices()

    def handles(self, model):
        return model.startswith(PREFIX) or model == "claude-code" or model.startswith("claude")

    @staticmethod
    def upstream_model(model):
        """App 选了具体模型就用它；旧名字 claude-code 用 agent-bridge 控制页设的模型。"""
        if model.startswith(PREFIX) and len(model) > len(PREFIX):
            return model[len(PREFIX):]
        return claude_model()

    # ---- 给 Claude 的环境 ----

    def env(self, app_model=""):
        env = {}
        model = self.upstream_model(app_model or "")
        if model:
            # 只用环境变量指定模型，子智能体和后台小任务也用同一个（和 agent-bridge 做法一致）
            env.update(ANTHROPIC_MODEL=model, CLAUDE_CODE_SUBAGENT_MODEL=model, ANTHROPIC_DEFAULT_HAIKU_MODEL=model)
        if EFFORT in ("none", "off"):
            env.update(CLAUDE_CODE_DISABLE_THINKING="1", MAX_THINKING_TOKENS="0")
        else:
            env["CLAUDE_CODE_EFFORT_LEVEL"] = EFFORT
            env["MAX_THINKING_TOKENS"] = {"low": "2000", "medium": "8000", "high": "16000",
                                          "xhigh": "24000", "max": "31999"}.get(EFFORT, "16000")
        return env, model

    def tools(self, ctx):
        rt = self.rt

        @tool("list_tasks", "列出絮语里正在进行或排队的任务（包括别的对话里的），以及最近结束的几个："
              "各自属于哪个对话、跑了多久、最近做到哪一步。用户问“在跑什么”“刚才那个任务怎么样了”时用。", {})
        async def list_tasks(args):
            return {"content": [{"type": "text", "text": rt.describe_tasks(current_run=ctx.run_id)}]}

        @tool("task_detail", "查看某个对话最近一次任务的详细步骤和结果。conversation 填对话标题里的几个字或对话 ID。",
              {"conversation": str})
        async def task_detail(args):
            return {"content": [{"type": "text", "text": rt.task_detail(str(args.get("conversation", "")))}]}

        return create_sdk_mcp_server("xuyu", tools=[list_tasks, task_detail])

    def append_prompt(self, ctx):
        others = self.rt.describe_tasks(current_run=ctx.run_id, brief=True)
        lines = [
            "你在「絮语」里和用户对话。絮语是用户自己的 iPhone App，回复会显示在手机上：用 Markdown，说重点。",
            f"这是对话「{ctx.title}」。用户可能同时在几个对话里各开着任务。",
            "想知道有哪些任务在跑、跑到哪一步了，用 mcp__xuyu__list_tasks 和 mcp__xuyu__task_detail 查看，不要猜。",
            f"现在是 {time.strftime('%Y-%m-%d %H:%M')}（服务器时间）。",
        ]
        if others:
            lines.append("这条消息开始时絮语里的其他任务：\n" + others)
        if ctx.system:
            lines.append(ctx.system)
        return "\n".join(lines)

    def first_prompt(self, ctx):
        """这个对话之前是别的模型在聊：把之前的内容带上。"""
        if not ctx.history:
            return ctx.text
        hist, total = [], 0
        for m in reversed(ctx.history):
            total += len(m["content"])
            if total > HISTORY_CHARS:
                break
            hist.append(f"{'用户' if m['role'] == 'user' else '助手'}：{m['content']}")
        return ("下面是这个对话之前的内容（由别的模型回答），供你接着聊：\n\n"
                + "\n\n".join(reversed(hist)) + "\n\n---\n\n用户现在说：\n" + ctx.text)

    # ---- 跑一次 ----

    async def run(self, ctx):
        if self.sem is None:
            self.sem = asyncio.Semaphore(MAX_CONCURRENT)
        sid = ctx.state.get("session_id")
        prompt = ctx.text if sid else self.first_prompt(ctx)
        env, model = self.env(ctx.model)
        err_tail = []
        options = ClaudeAgentOptions(
            cwd=WORKDIR,
            permission_mode="bypassPermissions",
            include_partial_messages=True,
            resume=sid,
            system_prompt={"type": "preset", "preset": "claude_code", "append": self.append_prompt(ctx)},
            mcp_servers={"xuyu": self.tools(ctx)},
            setting_sources=["user", "project", "local"],
            env=env,
            stderr=lambda line: (err_tail.append(line), len(err_tail) > 30 and err_tail.pop(0)),
        )
        if self.sem.locked():
            ctx.emit("note", {"text": f"⏳ 已有 {MAX_CONCURRENT} 个任务在跑，排队中…"})
        async with self.sem:
            if ctx.stop_requested:
                return Outcome("stopped", "")
            client = ClaudeSDKClient(options)
            self.clients[ctx.run_id] = client
            try:
                await client.connect()
                await client.query(prompt)
                return await self._consume(ctx, client, model, bool(sid))
            except asyncio.CancelledError:
                raise
            except Exception as e:
                tail = " ".join(err_tail[-3:]).strip()
                msg = (str(e) or type(e).__name__) + (f"（{short(tail, 300)}）" if tail else "")
                if ctx.stop_requested:
                    return Outcome("stopped", ctx.partial_text())
                return Outcome("error", ctx.partial_text(), msg)
            finally:
                self.clients.pop(ctx.run_id, None)
                try:
                    await asyncio.wait_for(client.disconnect(), 10)
                except BaseException:
                    pass

    async def _consume(self, ctx, client, model, resumed):
        block = ctx.next_block()          # 文字/思考块编号，整次回复内唯一
        open_blocks = {}                  # 流里的 index -> (kind, block)
        streamed = []                     # [(block, text)] 已逐字推过的文字，用来跳过随后的完整消息
        result = None
        any_stream = False
        async for msg in client.receive_response():
            if isinstance(msg, SystemMessage):
                if msg.subtype == "init":
                    sid = msg.data.get("session_id")
                    if sid:
                        ctx.save_state({**ctx.state, "session_id": sid})
                    ctx.emit("meta", {"text": f"{'🔄 接着上次的会话' if resumed else '🆕 新会话'} | 模型 `{model or '默认'}` | 思考 `{EFFORT}`"})
            elif isinstance(msg, StreamEvent):
                if msg.parent_tool_use_id:
                    continue
                any_stream = True
                ev = msg.event or {}
                t = ev.get("type")
                if t == "content_block_start":
                    kind = (ev.get("content_block") or {}).get("type")
                    if kind in ("text", "thinking"):
                        block = ctx.next_block()
                        open_blocks[ev.get("index")] = (kind, block)
                        if kind == "text":
                            streamed.append([block, ""])
                elif t == "content_block_delta":
                    d = ev.get("delta") or {}
                    kb = open_blocks.get(ev.get("index"))
                    if not kb:
                        continue
                    if d.get("type") == "text_delta" and d.get("text"):
                        ctx.delta("text", kb[1], d["text"])
                        for s in streamed:
                            if s[0] == kb[1]:
                                s[1] += d["text"]
                    elif d.get("type") == "thinking_delta" and d.get("thinking"):
                        ctx.delta("thinking", kb[1], d["thinking"])
                elif t == "content_block_stop":
                    open_blocks.pop(ev.get("index"), None)
            elif isinstance(msg, AssistantMessage):
                sub = bool(msg.parent_tool_use_id)
                for b in msg.content:
                    if isinstance(b, ToolUseBlock):
                        ctx.emit("step", {"id": b.id, "name": b.name, "detail": tool_detail(b.name, b.input),
                                          "input": short(json.dumps(b.input, ensure_ascii=False), 2000),
                                          "sub": sub})
                    elif sub:
                        continue
                    elif isinstance(b, TextBlock) and b.text.strip():
                        hit = next((s for s in streamed if s[1].strip() == b.text.strip()), None)
                        if hit:
                            streamed.remove(hit)       # 已经逐字推过
                        else:
                            ctx.delta("text", ctx.next_block(), b.text)
                    elif isinstance(b, ThinkingBlock) and b.thinking.strip() and not any_stream:
                        ctx.delta("thinking", ctx.next_block(), b.thinking)   # 中转不支持逐字时才用整段
            elif isinstance(msg, UserMessage):
                if isinstance(msg.content, list):
                    for b in msg.content:
                        if isinstance(b, ToolResultBlock):
                            ctx.emit("result", {"id": b.tool_use_id, "text": short(result_text(b.content), 600),
                                                "error": bool(b.is_error)})
            elif isinstance(msg, ResultMessage):
                result = msg
        ctx.flush()
        if result is None:
            return Outcome("stopped" if ctx.stop_requested else "error", ctx.partial_text(),
                           None if ctx.stop_requested else "Claude 没有给出结果就结束了")
        cost = f" | ${result.total_cost_usd:.4f}" if result.total_cost_usd else ""
        aborted = ctx.stop_requested or (result.terminal_reason or "").startswith("aborted")
        if aborted:
            ctx.emit("meta", {"text": f"🛑 已停止 | 耗时 {result.duration_ms / 1000:.1f}s | {result.num_turns} 轮{cost}"})
            return Outcome("stopped", ctx.partial_text())
        if result.is_error:
            err = result.result or "；".join(result.errors or []) or f"出错了（{result.subtype}）"
            ctx.emit("meta", {"text": f"❌ 出错 | 耗时 {result.duration_ms / 1000:.1f}s{cost}"})
            return Outcome("error", ctx.partial_text(), short(err, 500))
        ctx.emit("meta", {"text": f"✅ 完成 | 耗时 {result.duration_ms / 1000:.1f}s | {result.num_turns} 轮{cost}"})
        return Outcome("done", (result.result or ctx.partial_text()).strip())

    async def stop(self, ctx):
        client = self.clients.get(ctx.run_id)
        if client is not None:
            try:
                await asyncio.wait_for(client.interrupt(), 10)
            except BaseException:
                pass
