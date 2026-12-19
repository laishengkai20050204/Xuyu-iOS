"""用 Claude Agent SDK 直接驱动 Claude Code（v2.1 异步整包 + 任意文件 + 多模态产物）。

- 关闭逐字流式（include_partial_messages=False），大幅降低 CPU 与数据库写入开销；
- 每个对话保留自己的 Claude session_id，自动 resume 续聊；
- 用户上传的任意文件落在独立工作区 inbox/，路径自动注入上下文，由 Claude 按需用 Read/Bash 处理；
- 通过进程内 MCP 工具 xuyu 提供：
    * list_tasks / task_detail：查看其他后台任务
    * emit_artifact：向手机端交付任意文件产物（图片、图表、Excel、PDF、HTML 交互页、音视频等）
    * emit_card：向手机端交付原生结构化卡片（metrics 指标卡、key_value 键值卡、checklist 清单卡）
"""
import asyncio
import json
import os
import re
import time
import urllib.request

from claude_agent_sdk import (
    AssistantMessage,
    ClaudeAgentOptions,
    ClaudeSDKClient,
    ResultMessage,
    SystemMessage,
    TextBlock,
    ThinkingBlock,
    ToolResultBlock,
    ToolUseBlock,
    UserMessage,
    create_sdk_mcp_server,
    tool,
)

from . import Agent, Outcome

WORKDIR = os.getenv("CLAUDE_WORKDIR") or os.path.expanduser("~")
MAX_CONCURRENT = int(os.getenv("XUYU_CLAUDE_MAX", "2"))
EFFORT = os.getenv("XUYU_CLAUDE_EFFORT", "high")
HISTORY_CHARS = 60000

PRIMARY = {
    "Bash": "command", "Read": "file_path", "Write": "file_path", "Edit": "file_path",
    "MultiEdit": "file_path", "NotebookEdit": "notebook_path", "Grep": "pattern", "Glob": "pattern",
    "WebSearch": "query", "WebFetch": "url", "Task": "description", "Agent": "description",
    "Skill": "skill",
    "mcp__xuyu__emit_artifact": "title",
    "mcp__xuyu__emit_card": "title",
}

TOOL_LABELS = {
    "bash": "终端", "read": "读文件", "write": "写文件", "edit": "改文件", "multiedit": "改文件",
    "websearch": "搜索网页", "webfetch": "打开网页", "grep": "查找", "glob": "查找文件",
    "todowrite": "待办清单", "task": "子任务", "agent": "子任务", "toolsearch": "找工具",
    "mcp__xuyu__list_tasks": "查看任务",
    "mcp__xuyu__task_detail": "任务详情",
    "mcp__xuyu__emit_artifact": "生成产物",
    "mcp__xuyu__emit_card": "生成卡片",
}


def tool_label(name: str) -> str:
    n = (name or "").lower()
    if n in TOOL_LABELS:
        return TOOL_LABELS[n]
    if n.startswith("mcp__"):
        return name.split("__")[-1]
    return name or "工具"


def claude_model():
    return os.getenv("XUYU_DEFAULT_MODEL") or os.getenv("ANTHROPIC_MODEL")


PREFIX = "claude-agent/"
_models_cache = {"at": 0.0, "list": []}
NOT_CHAT = re.compile(r"image|banana|video|[itr]2v|kling|seedance|^wan\d|happyhorse|auto-review|embed|tts|whisper", re.I)
NOT_WORKING = re.compile(r"^grok-|-\d{6}$", re.I)
NOT_WORKING_IDS = {
    "MiniMax-H3", "gpt-5.5", "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8",
    "gemini-3.8-flash-high", "gemini-4-argon", "minimax-m3.1-flash",
}


def upstream_models():
    if time.time() - _models_cache["at"] < 600 and _models_cache["list"]:
        return _models_cache["list"]
    base = (os.getenv("ANTHROPIC_BASE_URL") or "https://api.anthropic.com").rstrip("/")
    token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    ids = []
    try:
        req = urllib.request.Request(
            base + "/v1/models?limit=1000",
            headers={
                "x-api-key": token,
                "Authorization": f"Bearer {token}",
                "anthropic-version": "2023-06-01",
                "User-Agent": "xuyu-backend",
            },
        )
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.loads(r.read())
        ids = [m.get("id") for m in data.get("data", []) if isinstance(m, dict) and m.get("id")]
        ids = [i for i in ids if not NOT_CHAT.search(i) and not NOT_WORKING.search(i) and i not in NOT_WORKING_IDS]
    except Exception as e:
        print(f"[claude-sdk] 读取上游模型列表失败：{type(e).__name__}", flush=True)
    if ids:
        _models_cache.update(at=time.time(), list=ids)
    return ids


def model_choices():
    default = claude_model()
    ids = upstream_models()
    rest = [m for m in ids if m != default]
    rest.sort(key=lambda m: (not m.startswith("claude"), m))
    ordered = ([default] if default else []) + rest
    host = (os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
    group = "Claude Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
    return [
        {"id": PREFIX + m, "label": m, "agent": "claude-sdk", "group": group, "default": m == default}
        for m in ordered
    ]


def short(s, n):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def fmt_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / (1024 * 1024):.1f} MB"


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
        return True

    @staticmethod
    def upstream_model(model):
        if model.startswith(PREFIX) and len(model) > len(PREFIX):
            return model[len(PREFIX):]
        return claude_model()

    def env(self, app_model=""):
        env = {}
        model = self.upstream_model(app_model or "")
        if model:
            env.update(
                ANTHROPIC_MODEL=model,
                CLAUDE_CODE_SUBAGENT_MODEL=model,
                ANTHROPIC_DEFAULT_HAIKU_MODEL=model,
            )
        if EFFORT in ("none", "off"):
            env.update(CLAUDE_CODE_DISABLE_THINKING="1", MAX_THINKING_TOKENS="0")
        else:
            env["CLAUDE_CODE_EFFORT_LEVEL"] = EFFORT
            env["MAX_THINKING_TOKENS"] = {
                "low": "2000", "medium": "8000", "high": "16000", "xhigh": "24000", "max": "31999",
            }.get(EFFORT, "16000")
        return env, model

    def tools(self, ctx):
        rt = self.rt

        @tool(
            "list_tasks",
            "列出絮语里正在进行或排队的任务（包括别的对话里的），以及最近结束的几个。",
            {},
        )
        async def list_tasks(args):
            return {"content": [{"type": "text", "text": rt.describe_tasks(current_run=ctx.run_id)}]}

        @tool(
            "task_detail",
            "查看某个对话最近一次任务的详细步骤和结果。conversation 填对话标题里的几个字或对话 ID。",
            {"conversation": str},
        )
        async def task_detail(args):
            return {"content": [{"type": "text", "text": rt.task_detail(str(args.get("conversation", "")))}]}

        @tool(
            "emit_artifact",
            "向用户的 iPhone 手机端直接交付一个文件产物（图片、图表 PNG/JPG、Excel、PDF、Word、单文件交互式 HTML、音视频、压缩包等）。"
            "当你生成了文件并希望用户直接在聊天里查看、预览或下载时，务必调用此工具。"
            "file_path 填文件绝对路径或工作区相对路径；title 填简短中文标题；kind 可留空自动识别（image/html/pdf/audio/video/file）。",
            {"file_path": str, "title": str, "kind": str},
        )
        async def emit_artifact(args):
            path = str(args.get("file_path") or "").strip()
            title = str(args.get("title") or "").strip()
            kind = str(args.get("kind") or "").strip().lower()
            try:
                art = ctx.register_artifact(path, title=title, kind=kind or None)
                return {
                    "content": [{
                        "type": "text",
                        "text": f"已登记产物：{art['title']}（{art['name']}，{art['kind']}，{fmt_size(art['size'])}，id={art['id']}）。手机端将在本轮回复中直接渲染展示。",
                    }]
                }
            except Exception as e:
                return {"content": [{"type": "text", "text": f"登记产物失败：{e}"}], "is_error": True}

        @tool(
            "emit_card",
            "向用户的 iPhone 手机端交付一张原生结构化卡片（用于展示关键指标、键值摘要或可勾选清单）。"
            "card_type 取值：metrics / key_value / checklist；title 为卡片标题；"
            "items_json 为 JSON 数组字符串，例如 metrics: [{\"label\":\"总支出\",\"value\":\"¥6420\",\"tone\":\"accent\"}]，"
            "checklist: [{\"label\":\"步骤一\",\"checked\":false,\"detail\":\"说明\"}]，"
            "key_value: [{\"label\":\"耗时\",\"value\":\"12s\"}]。",
            {"card_type": str, "title": str, "items_json": str},
        )
        async def emit_card(args):
            ctype = str(args.get("card_type") or "key_value").strip().lower()
            title = str(args.get("title") or "").strip()
            raw = str(args.get("items_json") or "[]").strip()
            try:
                items = json.loads(raw)
                if not isinstance(items, list):
                    raise ValueError("items_json 必须是 JSON 数组")
                card = ctx.register_card(ctype, title, items)
                return {"content": [{"type": "text", "text": f"已添加卡片「{card['title']}」（{len(card['items'])} 项）。"}]}
            except Exception as e:
                return {"content": [{"type": "text", "text": f"添加卡片失败：{e}"}], "is_error": True}

        return create_sdk_mcp_server("xuyu", tools=[list_tasks, task_detail, emit_artifact, emit_card])

    def append_prompt(self, ctx):
        others = self.rt.describe_tasks(current_run=ctx.run_id, brief=True)
        lines = [
            "你在「絮语」里和用户对话。絮语是用户自己的 iPhone App，回复会整包渲染在手机上：用清晰的 Markdown（支持标题、表格、代码块），直奔重点。",
            f"这是对话「{ctx.title}」。",
            f"本对话专属工作区目录：{ctx.workspace_dir}",
            f"  - 用户上传的附件存放于：{ctx.inbox_dir}",
            f"  - 你生成的交付文件请放到：{ctx.outbox_dir}（临时脚本可放 {ctx.scratch_dir}）",
            "交付富媒体产物规范：",
            "  - 当你需要交付图片、统计图表、Excel/CSV/PDF/Word、音频/视频，或交互式单文件 HTML（如可视化看板、小工具）时，先写到 outbox 目录，再调用 mcp__xuyu__emit_artifact 登记，手机端就会直接内嵌图片、弹窗交互或用 QuickLook 打开。",
            "  - 遇到核心指标汇总或待办清单时，可调用 mcp__xuyu__emit_card 输出原生卡片。",
            "想知道有哪些后台任务在跑，用 mcp__xuyu__list_tasks 和 mcp__xuyu__task_detail 查看，不要猜。",
            f"现在是 {time.strftime('%Y-%m-%d %H:%M')}（服务器时间）。",
        ]
        if others:
            lines.append("当前其他后台任务：\n" + others)
        if ctx.system:
            lines.append(ctx.system)
        return "\n".join(lines)

    def build_user_prompt(self, ctx):
        parts = []
        if ctx.attachments:
            lines = ["[本轮用户附带的文件（均已保存在工作区 inbox）]"]
            for f in ctx.attachments:
                abs_path = ctx.abs_file_path(f["rel_path"])
                dim = ""
                meta = f.get("meta") or {}
                if meta.get("width") and meta.get("height"):
                    dim = f", {meta['width']}x{meta['height']}"
                lines.append(f"- {f['name']} ({f['mime']}, {fmt_size(f['size'])}{dim}) -> 路径: {abs_path}")
            lines.append("请根据文件类型自行决定用 Read 工具直接查看（图片/PDF/文本）或用 Bash(Python) 解析处理。")
            parts.append("\n".join(lines))
        text = ctx.text.strip()
        if text:
            parts.append(text)
        elif ctx.attachments:
            parts.append("请查看并处理我发送的上述文件。")
        return "\n\n".join(parts)

    def first_prompt(self, ctx):
        body = self.build_user_prompt(ctx)
        if not ctx.history:
            return body
        hist, total = [], 0
        for m in reversed(ctx.history):
            total += len(m["content"])
            if total > HISTORY_CHARS:
                break
            hist.append(f"{'用户' if m['role'] == 'user' else '助手'}：{m['content']}")
        return (
            "下面是这个对话之前的内容，供你接着聊：\n\n"
            + "\n\n".join(reversed(hist))
            + "\n\n---\n\n用户现在说：\n"
            + body
        )

    async def run(self, ctx):
        if self.sem is None:
            self.sem = asyncio.Semaphore(MAX_CONCURRENT)
        sid = ctx.state.get("session_id")
        prompt = self.build_user_prompt(ctx) if sid else self.first_prompt(ctx)
        env, model = self.env(ctx.model)
        err_tail = []
        options = ClaudeAgentOptions(
            cwd=WORKDIR,
            permission_mode="bypassPermissions",
            include_partial_messages=False,
            resume=sid,
            system_prompt={"type": "preset", "preset": "claude_code", "append": self.append_prompt(ctx)},
            mcp_servers={"xuyu": self.tools(ctx)},
            setting_sources=["user", "project", "local"],
            env=env,
            stderr=lambda line: (err_tail.append(line), len(err_tail) > 30 and err_tail.pop(0)),
        )
        if self.sem.locked():
            ctx.set_progress(f"已有 {MAX_CONCURRENT} 个任务在跑，排队中…")
        async with self.sem:
            if ctx.stop_requested:
                return Outcome("stopped", "")
            ctx.set_progress("正在思考…")
            client = ClaudeSDKClient(options)
            self.clients[ctx.run_id] = client
            try:
                await client.connect()
                await client.query(prompt)
                return await self._consume(ctx, client, model)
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

    async def _consume(self, ctx, client, model):
        result = None
        async for msg in client.receive_response():
            if isinstance(msg, SystemMessage):
                if msg.subtype == "init":
                    sid = msg.data.get("session_id")
                    if sid:
                        ctx.save_state({**ctx.state, "session_id": sid})
            elif isinstance(msg, AssistantMessage):
                sub = bool(msg.parent_tool_use_id)
                for b in msg.content:
                    if isinstance(b, ToolUseBlock):
                        det = tool_detail(b.name, b.input)
                        ctx.add_step(
                            step_id=b.id,
                            name=b.name,
                            detail=det,
                            inp=short(json.dumps(b.input, ensure_ascii=False), 2000),
                            sub=sub,
                        )
                        lbl = tool_label(b.name)
                        ctx.set_progress(f"正在用 {lbl}" + (f" · {short(det, 36)}" if det else "…"))
                    elif sub:
                        continue
                    elif isinstance(b, ThinkingBlock) and b.thinking.strip():
                        ctx.add_thinking(b.thinking)
                        ctx.set_progress("正在思考…")
                    elif isinstance(b, TextBlock) and b.text.strip():
                        ctx.add_text(b.text)
                        ctx.set_progress("正在整理回复…")
            elif isinstance(msg, UserMessage):
                if isinstance(msg.content, list):
                    for b in msg.content:
                        if isinstance(b, ToolResultBlock):
                            ctx.finish_step(
                                step_id=b.tool_use_id,
                                text=short(result_text(b.content), 800),
                                failed=bool(b.is_error),
                            )
            elif isinstance(msg, ResultMessage):
                result = msg

        if result is None:
            return Outcome(
                "stopped" if ctx.stop_requested else "error",
                ctx.partial_text(),
                None if ctx.stop_requested else "智能体没有返回结果就结束了",
            )

        stats = {
            "duration_ms": int(result.duration_ms or 0),
            "turns": int(result.num_turns or 0),
            "cost_usd": float(result.total_cost_usd or 0.0),
            "model": model or "",
        }
        aborted = ctx.stop_requested or (result.terminal_reason or "").startswith("aborted")
        if aborted:
            return Outcome("stopped", ctx.partial_text(), stats=stats)
        if result.is_error:
            err = result.result or "；".join(result.errors or []) or f"出错了（{result.subtype}）"
            return Outcome("error", ctx.partial_text(), short(err, 500), stats=stats)
        final_text = (result.result or ctx.partial_text()).strip()
        return Outcome("done", final_text, stats=stats)

    async def stop(self, ctx):
        client = self.clients.get(ctx.run_id)
        if client is not None:
            try:
                await asyncio.wait_for(client.interrupt(), 10)
            except BaseException:
                pass
