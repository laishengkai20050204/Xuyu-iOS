"""Codex SDK 配置常量、TOML 写入、异步工具客户端与动态工具 Schema 定义。"""
from __future__ import annotations

import json
import os
import re
import threading
from concurrent.futures import ThreadPoolExecutor
from typing import Any

from openai_codex.client import CodexClient, CodexConfig
from openai_codex.errors import TransportClosedError

from ._common import short

PREFIX = "openai-agent/"
ALT_PREFIX = "codex-agent/"
DEFAULT_EFFORT = (
    os.getenv("XUYU_CODEX_EFFORT")
    or os.getenv("XUYU_OPENAI_EFFORT")
    or os.getenv("DEFAULT_REASONING_EFFORT")
    or "high"
)
CODEX_API_KEY_ENV = "XUYU_CODEX_API_KEY"
EXCLUDED_SHELL_ENVS = [
    CODEX_API_KEY_ENV,
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_API_KEY",
    "OPENAI_API_KEY",
    "AGENT_API_KEY",
    "ATOMIC_SERVE_KEY",
    "XUYU_ACCESS_CODE",
]
VALID_EFFORTS = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")
IMAGE_MIMES = ("image/png", "image/jpeg", "image/webp", "image/gif")
MAX_IMAGE_BYTES = 10 * 1024 * 1024
TOML_KEY_RE = re.compile(r"^[A-Za-z0-9_-]+$")

CODEX_TOOL_LABELS = {
    "bash": "终端",
    "edit": "改文件",
    "write": "写文件",
    "read": "读文件",
    "fetch_url": "打开网页",
    "web_search": "搜索网页",
    "search_conversations": "搜索历史对话",
    "recent_conversations": "查看最近对话",
    "read_conversation": "读取历史对话",
    "list_tasks": "查看任务",
    "task_detail": "任务详情",
    "emit_artifact": "生成产物",
    "emit_ui": "生成原生界面",
    "emit_doc": "生成活文档",
    "load_skill": "加载技能",
    "manage_skill": "管理技能",
    "ask_user": "向你提问",
    "read_artifact_state": "读取交互状态",
    "read_memory": "读取记忆",
    "update_memory": "更新记忆",
    "save_memory": "保存记忆",
    "delete_memory": "遗忘记忆",
    "search_memory": "检索记忆",
    "create_schedule": "创建定时任务",
    "list_schedules": "查看定时任务",
    "delete_schedule": "删除定时任务",
    "play_music": "播放手机音乐",
    "control_music": "控制手机播放",
    "agent": "子代理",
    "agent.spawnagent": "创建子代理",
    "agent.wait": "等待子代理",
    "agent.sendinput": "子代理协作",
    "agent.sendmessage": "子代理消息",
    "agent.followuptask": "子代理追问",
    "agent.resumeagent": "恢复子代理",
    "agent.closeagent": "关闭子代理",
    "agent.interruptagent": "中止子代理",
    "agent.listagents": "查看子代理",
    "subagentactivity": "子代理活动",
    "local_exec": "本机终端",
    "local_read": "本机读文件",
    "local_write": "本机写文件",
    "local_edit": "本机改文件",
    "local_list": "本机列目录",
    "local_search": "本机搜索",
    "local_open": "本机打开",
    "local_browser": "本机浏览器",
}

CODEX_PRIMARY_ARG = {
    "fetch_url": "url",
    "web_search": "query",
    "search_conversations": "query",
    "recent_conversations": "limit",
    "read_conversation": "conversation",
    "task_detail": "conversation",
    "emit_artifact": "title",
    "emit_ui": "title",
    "emit_doc": "title",
    "load_skill": "name",
    "manage_skill": "name",
    "ask_user": "title",
    "read_artifact_state": "artifact_id",
    "update_memory": "summary",
    "save_memory": "content",
    "search_memory": "query",
    "delete_memory": "memory_id",
    "create_schedule": "name",
    "delete_schedule": "schedule_id",
    "play_music": "query",
    "control_music": "action",
    "local_exec": "command",
    "local_read": "path",
    "local_write": "path",
    "local_edit": "path",
    "local_list": "path",
    "local_search": "pattern",
    "local_open": "target",
    "local_browser": "action",
}

_config_locks_guard = threading.Lock()
_config_locks: dict[str, threading.Lock] = {}


def _get_config_lock(codex_home: str) -> threading.Lock:
    with _config_locks_guard:
        lk = _config_locks.get(codex_home)
        if lk is None:
            lk = threading.Lock()
            _config_locks[codex_home] = lk
        return lk


def _toml_str(val: str) -> str:
    return json.dumps(str(val), ensure_ascii=False)


def _toml_key(key: str) -> str:
    s = str(key)
    return s if TOML_KEY_RE.match(s) else _toml_str(s)


def _toml_inline_table(mapping: dict[str, Any]) -> str:
    pairs = [f"{_toml_key(k)} = {_toml_str(v)}" for k, v in mapping.items() if v is not None]
    return "{ " + ", ".join(pairs) + " }"


def _write_codex_config(codex_home: str, base_url: str, custom_mcp_servers: dict[str, dict]) -> list[str]:
    """按账号写入隔离的 CODEX_HOME/config.toml（不落盘任何上游 API Key），返回跳过项提示。"""
    os.makedirs(codex_home, mode=0o700, exist_ok=True)
    lines = [
        'model_provider = "modelflare"',
        "disable_response_storage = true",
        "",
        "[model_providers.modelflare]",
        'name = "Modelflare"',
        f"base_url = {_toml_str(base_url)}",
        f"env_key = {_toml_str(CODEX_API_KEY_ENV)}",
        'wire_api = "responses"',
        "",
        "[shell_environment_policy]",
        'inherit = "all"',
        "exclude = [" + ", ".join(_toml_str(k) for k in EXCLUDED_SHELL_ENVS) + "]",
    ]

    skipped_notes: list[str] = []
    for name, cfg in sorted((custom_mcp_servers or {}).items()):
        if not name or name == "xuyu" or not isinstance(cfg, dict):
            continue
        mtype = str(cfg.get("type") or "").strip().lower()
        sec_key = _toml_key(name)
        if mtype == "http" and cfg.get("url"):
            lines.extend([
                "",
                f"[mcp_servers.{sec_key}]",
                f"url = {_toml_str(cfg['url'])}",
            ])
            headers = cfg.get("headers")
            if isinstance(headers, dict) and headers:
                lines.append(f"http_headers = {_toml_inline_table(headers)}")
        elif mtype == "sse" and cfg.get("url"):
            # Codex CLI 0.179.0 的远程 MCP 仅支持 Streamable HTTP，不支持旧式纯 SSE 端点
            skipped_notes.append(
                f"提示：自定义 MCP「{name}」为旧式 SSE 传输，Codex 运行时仅支持 Streamable HTTP 与 Stdio，本次已跳过；如需使用可切换 Claude 模型或改为 Streamable HTTP。"
            )
        elif mtype == "stdio" and cfg.get("command"):
            lines.extend([
                "",
                f"[mcp_servers.{sec_key}]",
                f"command = {_toml_str(cfg['command'])}",
            ])
            args = cfg.get("args")
            if isinstance(args, list) and args:
                lines.append("args = [" + ", ".join(_toml_str(a) for a in args) + "]")
            env_map = cfg.get("env")
            if isinstance(env_map, dict) and env_map:
                lines.append(f"env = {_toml_inline_table(env_map)}")

    content = "\n".join(lines) + "\n"
    cfg_path = os.path.join(codex_home, "config.toml")
    with _get_config_lock(codex_home):
        if os.path.isfile(cfg_path):
            try:
                if open(cfg_path, encoding="utf-8").read() == content:
                    return skipped_notes
            except OSError:
                pass
        tmp_path = cfg_path + f".tmp.{os.getpid()}.{threading.get_ident()}"
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.replace(tmp_path, cfg_path)
    return skipped_notes


class _AsyncToolCodexClient(CodexClient):
    """将 item/tool/call 动态工具回调卸载到独立线程池的 CodexClient。

    防止耗时的 web_search / fetch_url 阻塞单线程 _reader_loop，确保：
    1) 用户点「停止」时 turn/interrupt 响应能被立即读取；
    2) 模型一次并行调用多个动态工具时可以真正并发执行。
    """

    def __init__(self, config: CodexConfig | None = None, approval_handler=None) -> None:
        super().__init__(config=config, approval_handler=approval_handler)
        self._tool_pool = ThreadPoolExecutor(max_workers=4, thread_name_prefix="codex-dyn-tool")

    def close(self) -> None:
        try:
            self._tool_pool.shutdown(wait=False, cancel_futures=True)
        except Exception:
            pass
        super().close()

    def _run_tool_request(self, msg: dict[str, Any]) -> None:
        req_id = msg.get("id")
        try:
            response = self._handle_server_request(msg)
        except Exception as e:
            response = {
                "contentItems": [{"type": "inputText", "text": f"工具执行异常：{type(e).__name__}: {e}"}],
                "success": False,
            }
        try:
            self._write_message({"id": req_id, "result": response})
        except (TransportClosedError, BrokenPipeError, OSError, ValueError):
            pass

    def _reader_loop(self) -> None:
        try:
            while True:
                msg = self._read_message()
                if "method" in msg and "id" in msg:
                    if msg.get("method") == "item/tool/call":
                        self._tool_pool.submit(self._run_tool_request, msg)
                    else:
                        response = self._handle_server_request(msg)
                        self._write_message({"id": msg["id"], "result": response})
                    continue
                if "method" in msg and "id" not in msg:
                    method = msg["method"]
                    if isinstance(method, str):
                        self._router.route_notification(
                            self._coerce_notification(method, msg.get("params"))
                        )
                    continue
                self._router.route_response(msg)
        except BaseException as exc:
            self._router.fail_all(exc)


def _tool_label(name: str) -> str:
    n = (name or "").lower()
    if n in CODEX_TOOL_LABELS:
        return CODEX_TOOL_LABELS[n]
    if n.startswith("mcp__"):
        return name.split("__")[-1]
    return name or "工具"


def _step_detail(name: str, args: Any) -> str:
    if not isinstance(args, dict):
        return short(args, 200) if args else ""
    key = CODEX_PRIMARY_ARG.get(name)
    if key and args.get(key) is not None:
        return short(args[key], 200)
    for k in ("query", "file_path", "path", "url", "command", "title", "conversation"):
        if args.get(k) is not None:
            return short(args[k], 200)
    return ""


def _build_dynamic_tool_specs(include_local_tools: bool = False) -> list[dict[str, Any]]:
    """声明注册到 Codex thread/start 的全部 Xuyu 动态工具（full 模式；local 模式额外注入 7 个本机工具）。"""
    specs = [
        {
            "type": "function",
            "name": "web_search",
            "description": (
                "联网搜索实时信息、新闻、文档、价格与最新动态（返回摘要与来源链接）。"
                "需要查最新信息或你不确定的事实时务必使用；细读某个网页正文请配合 fetch_url。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {"query": {"type": "string", "description": "搜索关键词"}},
                "required": ["query"],
            },
        },
        {
            "type": "function",
            "name": "fetch_url",
            "description": "抓取指定 http/https 网页的正文文本（配合 web_search 细读来源页面）。",
            "inputSchema": {
                "type": "object",
                "properties": {"url": {"type": "string", "description": "要读取的网页 URL"}},
                "required": ["url"],
            },
        },
        {
            "type": "function",
            "name": "search_conversations",
            "description": "按关键词搜索当前账号下其他历史对话的标题与消息内容（支持空格分隔多词），返回命中的对话 ID、时间与上下文片段。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "搜索关键词（支持空格分隔多个词）"},
                    "limit": {"type": "integer", "description": "返回对话条数上限，默认 8，最大 15"},
                },
                "required": ["query"],
            },
        },
        {
            "type": "function",
            "name": "recent_conversations",
            "description": "按最近更新时间倒序列出当前账号下的其他最近历史对话（含标题、conv_id、时间、消息数与摘要）。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "limit": {"type": "integer", "description": "返回对话数量，默认 10，最大 25"},
                },
            },
        },
        {
            "type": "function",
            "name": "read_conversation",
            "description": "分页读取当前账号下指定历史对话的具体消息与产物列表。先用 search_conversations 或 recent_conversations 定位，再精读上下文。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "conversation": {"type": "string", "description": "目标对话的 conv_id 或标题关键词"},
                    "offset": {"type": "integer", "description": "起始消息索引（0-based，默认 0）"},
                    "limit": {"type": "integer", "description": "本次读取条数（默认 12，最大 30）"},
                    "from_end": {"type": "boolean", "description": "设为 true 时读取最后 limit 条消息"},
                },
                "required": ["conversation"],
            },
        },
        {
            "type": "function",
            "name": "list_tasks",
            "description": "列出当前账号下正在运行、排队以及最近结束的后台任务。",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "type": "function",
            "name": "task_detail",
            "description": "查看当前账号下某个对话最近一次任务的详细步骤和结果。conversation 填对话标题关键词或对话 ID。",
            "inputSchema": {
                "type": "object",
                "properties": {"conversation": {"type": "string", "description": "对话标题关键词或对话 ID"}},
                "required": ["conversation"],
            },
        },
        {
            "type": "function",
            "name": "create_schedule",
            "description": "为当前账号创建一个定时执行或定时提醒任务，到期自动运行智能体并通过 Bark 推送到手机。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": {"type": "string", "description": "任务简短名称（如 每日科技简报）"},
                    "prompt": {"type": "string", "description": "到期时发给智能体的完整指令"},
                    "schedule_kind": {"type": "string", "enum": ["daily", "interval", "once"], "description": "daily 每天固定时刻 | interval 周期每隔N分钟/小时 | once 一次性"},
                    "time_spec": {"type": "string", "description": "daily 填 HH:MM（如 08:30）；interval 填 30m/2h；once 填 +30m/+2h/HH:MM/YYYY-MM-DD HH:MM"},
                },
                "required": ["name", "prompt", "schedule_kind", "time_spec"],
            },
        },
        {
            "type": "function",
            "name": "list_schedules",
            "description": "列出当前账号下所有的定时任务及其下次执行时间。",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "type": "function",
            "name": "delete_schedule",
            "description": "按 schedule_id 删除或取消一个定时任务。",
            "inputSchema": {
                "type": "object",
                "properties": {"schedule_id": {"type": "string", "description": "定时任务 ID（如 sch_xxxx）"}},
                "required": ["schedule_id"],
            },
        },
        {
            "type": "function",
            "name": "emit_artifact",
            "description": (
                "向用户端直接交付一个文件产物（图片、图表 PNG/JPG、SVG、Excel、PDF、Word、单文件交互式 HTML、音视频、压缩包等）。"
                "先将文件写入 outbox 目录再调用本工具。"
                "HTML 与 SVG 工件必须同时完整支持浅色与深色双主题（禁止写死纯白背景或单主题文字色）。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "file_path": {"type": "string", "description": "文件绝对路径或相对工作区/outbox 的路径"},
                    "title": {"type": "string", "description": "简短中文标题"},
                    "kind": {"type": "string", "description": "可选：image/svg/html/pdf/audio/video/file"},
                    "mode": {"type": "string", "description": "可选：static/synced/prompt（html 默认 synced）"},
                    "scope": {"type": "string", "description": "session（默认）或 account（常驻账号工作台，删对话不丢）"},
                    "artifact_id": {"type": "string", "description": "可选：填已有账号工件 ID 以原地升级文件并保留全部历史 state"},
                    "description": {"type": "string", "description": "可选：工作台卡片一句话简介"},
                },
                "required": ["file_path"],
            },
        },
        {
            "type": "function",
            "name": "emit_ui",
            "description": (
                "向用户端渲染一张极简曜石风格的原生声明式 SDUI 交互界面（自动适配深浅色、零 WebView 延迟、状态实时同步）。"
                "支持布局：vstack/hstack/grid(columns:2|3)/box(surface:card|subtle|none)/divider；"
                "展示：text(style:title|headline|body|caption|mono,tone)/metric(label,value,delta,tone)/kv(label,value,tone)/badge(text,tone)/progress(label,value:0..1,detail)/chart(kind:line|bar|area,series:[{x,y}])；"
                "交互（均用 bind 绑定 state 键）：toggle(style:switch|check,label,default)/choice(options:[纯字符串],multi)/slider(min,max,step,unit)/input(placeholder,multiline)；"
                "动作：button(label,style:primary|secondary|destructive,action:{type:set_state|submit|copy|open_url,...})；"
                "任意节点支持 when:{eq:[k,v]|neq:[k,v]|truthy:k|falsy:k} 实现纯端侧多 Tab/筛选/折叠切换。"
                "语义 tone 仅用 primary/secondary/muted/accent/success/warning/danger，禁止写色值。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": {"type": "string", "description": "卡片标题"},
                    "ui_json": {
                        "type": "string",
                        "description": "JSON 字符串：{\"state\":{...},\"root\":{\"type\":\"vstack\",\"children\":[...]}}",
                    },
                    "description": {"type": "string", "description": "可选：卡片副标题说明"},
                    "scope": {"type": "string", "description": "session（默认）或 account（保存到我的工件）"},
                    "artifact_id": {"type": "string", "description": "可选：填已有账号 SDUI 工件 ID 以原地刷新界面并保留状态"},
                },
                "required": ["title", "ui_json"],
            },
        },
        {
            "type": "function",
            "name": "ask_user",
            "description": (
                "向用户弹出原生交互式提问/确认表单卡片（支持 single_choice / multi_choice / slider / toggle / text）。"
                "注意：options 必须是纯字符串数组（如 [\"选项A\",\"选项B\"]），不要传 {label, value} 对象。"
                "示例 fields_json："
                "[{\"id\":\"q1\",\"type\":\"single_choice\",\"label\":\"偏好\",\"options\":[\"选项A\",\"选项B\"],\"required\":true},"
                "{\"id\":\"q2\",\"type\":\"text\",\"label\":\"补充说明\",\"placeholder\":\"选填\"}]"
                "。调用成功后只用一两句话简短提示用户在下方卡片中点选提交并立即结束本轮回复，用户提交后系统会自动续跑。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": {"type": "string", "description": "表单标题"},
                    "fields_json": {"type": "string", "description": "字段数组 JSON 字符串（options 为纯字符串数组）"},
                    "description": {"type": "string", "description": "可选：简短说明"},
                    "submit_label": {"type": "string", "description": "可选：提交按钮文案"},
                },
                "required": ["title", "fields_json"],
            },
        },
        {
            "type": "function",
            "name": "read_artifact_state",
            "description": "读取本对话或当前账号常驻工作台中交互式工件的最新状态与源码路径。artifact_id 留空返回全部。",
            "inputSchema": {
                "type": "object",
                "properties": {"artifact_id": {"type": "string", "description": "可选：指定工件 ID"}},
            },
        },
        {
            "type": "function",
            "name": "read_memory",
            "description": "读取当前用户专属的跨对话长期记忆列表（含 id、分类、置顶状态与内容）。",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "type": "function",
            "name": "search_memory",
            "description": "按关键词检索当前用户的跨对话长期记忆（用于查找未默认展开的更早记忆）。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "搜索关键词"},
                    "category": {"type": "string", "enum": ["profile", "preference", "project", "rule"]},
                },
                "required": ["query"],
            },
        },
        {
            "type": "function",
            "name": "save_memory",
            "description": "保存或更新一条精炼的跨对话长期记忆。category 取值：profile(背景)/preference(偏好)/project(项目)/rule(约定)。更新已有条目时传入 memory_id。切勿保存密码、密钥或 Token。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "content": {"type": "string", "description": "精炼的单条记忆内容（500 字以内）"},
                    "category": {"type": "string", "enum": ["profile", "preference", "project", "rule"]},
                    "memory_id": {"type": "string", "description": "可选：更新已有条目时传其 id"},
                },
                "required": ["content"],
            },
        },
        {
            "type": "function",
            "name": "delete_memory",
            "description": "根据 memory_id 删除一条不再准确或用户要求忘掉的长期记忆。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "memory_id": {"type": "string", "description": "要删除的记忆 id（如 mem_xxx）"},
                },
                "required": ["memory_id"],
            },
        },
        {
            "type": "function",
            "name": "emit_doc",
            "description": (
                "向用户端交付一篇絮语原生活文档（Xuyu Docs）：支持手机端纸张感阅读、轻点任意段落留批注或轻编辑、"
                "一键唤醒你按 artifact_id 原地修订升级（v1→v2），并支持右上角一键导出精美中文 Word(.docx) / PDF / Markdown。"
                "凡是起草或迭代方案、文章、论文草稿、报告、纪要或长篇文档时优先调用此工具。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": {"type": "string", "description": "文档标题"},
                    "markdown": {"type": "string", "description": "完整 Markdown 正文（建议结构清晰、合理分段与小节标题，方便按段批注）"},
                    "description": {"type": "string", "description": "可选：一句话文档摘要或修订说明"},
                    "scope": {"type": "string", "description": "session（默认）或 account（保存到我的工件）"},
                    "artifact_id": {"type": "string", "description": "可选：修订已有活文档时填入原文档 ID 实现原地升级"},
                },
                "required": ["title", "markdown"],
            },
        },
        {
            "type": "function",
            "name": "load_skill",
            "description": (
                "按需加载指定专业技能的完整操作手册（SKILL.md）或该技能目录内的附带参考文件。"
                "仅当任务匹配技能目录中的某项技能时调用；传 name='list' 可查看全部可用技能。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": {"type": "string", "description": "技能名称或别名（如 docx / xlsx / pptx / pdf / list）"},
                    "file": {"type": "string", "description": "可选：加载该技能目录内的附带资源文件相对路径"},
                },
                "required": ["name"],
            },
        },
        {
            "type": "function",
            "name": "play_music",
            "description": (
                "在用户手机/电脑的絮语内置播放器中搜索并播放单曲、设置或批量追加播放列表，并可同时指定播放模式（支持后台熄屏与锁屏控制）。"
                "query/queries 必须填具体歌名（或“歌名 歌手”），禁止填“最近热门歌曲/好听的歌”这类泛词；用户要听某歌手热门歌或泛推荐时，由你直接挑选 4–6 首具体代表作填入 queries。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "单曲：歌名、歌手+歌名、风格关键词或公开音频 URL"},
                    "queries": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "歌单/批量：多首歌曲名列表（最多 12 首）",
                    },
                    "mode": {"type": "string", "description": "play（默认，立即播放）/ enqueue（加入队列）/ replace（替换整个播放列表）"},
                    "play_mode": {"type": "string", "description": "可选：list_loop（列表循环）/ sequence（顺序播放）/ single_loop（单曲循环）/ shuffle（随机播放）"},
                },
            },
        },
        {
            "type": "function",
            "name": "control_music",
            "description": "控制用户手机/电脑上的絮语内置播放器（pause / resume / stop / next / prev / volume / seek / mode / play_index / remove / clear / status）。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": {"type": "string", "description": "pause / resume / stop / next / prev / volume / seek / mode / play_index / remove / clear / status"},
                    "value": {"type": "number", "description": "可选：volume 传 0~1 或 0~100；seek 传秒数；play_index / remove 传从 1 开始的序号"},
                    "play_mode": {"type": "string", "description": "可选：action=mode 时指定 list_loop / sequence / single_loop / shuffle"},
                    "query": {"type": "string", "description": "可选：action=remove 时按歌名/歌手关键词移除"},
                },
                "required": ["action"],
            },
        },
        {
            "type": "function",
            "name": "manage_skill",
            "description": (
                "管理当前用户的可扩展自定义技能（支持新增/更新/删除/列出，写入后下轮立即按需热生效）。"
                "仅在用户明确要求沉淀新技能或修改/删除已有自定义技能时调用。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": {"type": "string", "description": "save（新增或更新）| delete（删除）| list（列出）"},
                    "name": {"type": "string", "description": "技能英文短名（小写字母/数字/-/_，如 paper-polish）"},
                    "description": {"type": "string", "description": "save 时必填：一句话触发说明（≤100字）"},
                    "content": {"type": "string", "description": "save 时必填：完整 Markdown 技能规范正文"},
                    "aliases": {"type": "string", "description": "可选：逗号分隔的别名"},
                    "requires_full": {"type": "boolean", "description": "可选：是否需要宿主机命令行权限（纯提示词/工作流技能默认 false）"},
                },
                "required": ["action"],
            },
        },
    ]
    if include_local_tools:
        specs.extend([
            {
                "type": "function",
                "name": "local_exec",
                "description": (
                    "在用户的 Windows 本地电脑上执行 PowerShell（默认）或 cmd 命令（全自动放行）。"
                    "cwd 可选（默认使用本对话的本地工作目录或 %USERPROFILE%）；shell 可选 powershell（默认）或 cmd。"
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "command": {"type": "string", "description": "要执行的命令"},
                        "cwd": {"type": "string", "description": "可选：工作目录路径"},
                        "shell": {"type": "string", "enum": ["powershell", "cmd"], "description": "可选：powershell（默认）或 cmd"},
                        "timeout_sec": {"type": "integer", "description": "可选：超时秒数（默认 120，最大 300）"},
                    },
                    "required": ["command"],
                },
            },
            {
                "type": "function",
                "name": "local_read",
                "description": "读取用户 Windows 电脑上的文本文件。支持可选 start_line / end_line（1-based 含首尾）。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "path": {"type": "string", "description": "文件绝对路径或相对工作目录路径"},
                        "start_line": {"type": "integer", "description": "可选：起始行号（1-based）"},
                        "end_line": {"type": "integer", "description": "可选：结束行号（1-based）"},
                    },
                    "required": ["path"],
                },
            },
            {
                "type": "function",
                "name": "local_write",
                "description": "在用户 Windows 电脑上创建或覆盖写入文本文件（自动创建父目录）。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "path": {"type": "string", "description": "目标文件路径"},
                        "content": {"type": "string", "description": "写入的完整文本内容"},
                    },
                    "required": ["path", "content"],
                },
            },
            {
                "type": "function",
                "name": "local_edit",
                "description": "在用户 Windows 电脑上精确替换文件内容（默认仅替换第一处）。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "path": {"type": "string", "description": "目标文件路径"},
                        "old_text": {"type": "string", "description": "要替换的原文本"},
                        "new_text": {"type": "string", "description": "替换后的新文本"},
                        "replace_all": {"type": "boolean", "description": "可选：是否替换全部匹配项"},
                    },
                    "required": ["path", "old_text", "new_text"],
                },
            },
            {
                "type": "function",
                "name": "local_list",
                "description": "列出用户 Windows 电脑上的目录内容（自动跳过 .git / node_modules / target / __pycache__）。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "path": {"type": "string", "description": "可选：目录路径（默认工作目录或 %USERPROFILE%）"},
                        "max_depth": {"type": "integer", "description": "可选：遍历深度（默认 2，最大 5）"},
                    },
                },
            },
            {
                "type": "function",
                "name": "local_search",
                "description": "在用户 Windows 电脑上按文件名（mode='name'）或文件内容（mode='content'，默认）递归搜索。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "pattern": {"type": "string", "description": "搜索关键词（大小写不敏感子串）"},
                        "path": {"type": "string", "description": "可选：搜索根目录"},
                        "mode": {"type": "string", "enum": ["content", "name"], "description": "可选：content（默认）或 name"},
                    },
                    "required": ["pattern"],
                },
            },
            {
                "type": "function",
                "name": "local_open",
                "description": "使用 Windows 默认程序打开用户电脑上的本地文件、文件夹、应用或网址。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "target": {"type": "string", "description": "要打开的路径、文件或 URL"},
                    },
                    "required": ["target"],
                },
            },
            {
                "type": "function",
                "name": "local_browser",
                "description": (
                    "控制用户 Windows 电脑上的真实 Chrome/Edge 浏览器（CDP）。未启动时会自动打开独立配置目录浏览器并保留登录态。"
                    "action 支持：launch / status / tabs / new_tab / select_tab / close_tab / navigate / back / forward / reload / snapshot / click / fill / press_key / scroll / eval / screenshot / wait。"
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "action": {
                            "type": "string",
                            "enum": [
                                "launch", "status", "tabs", "new_tab", "select_tab", "close_tab",
                                "navigate", "back", "forward", "reload", "snapshot", "click",
                                "fill", "press_key", "scroll", "eval", "screenshot", "wait",
                            ],
                            "description": "浏览器操作类型",
                        },
                        "url": {"type": "string", "description": "navigate / new_tab 的目标网址"},
                        "tab_id": {"type": "string", "description": "可选：目标标签页 ID"},
                        "ref": {"type": "integer", "description": "snapshot 返回的元素编号（用于 click / fill）"},
                        "selector": {"type": "string", "description": "可选：CSS 选择器（用于 click / fill / wait）"},
                        "text": {"type": "string", "description": "click 按可见文本点击，或 fill 要输入的文本"},
                        "x": {"type": "number", "description": "可选：click 的页面 X 坐标"},
                        "y": {"type": "number", "description": "可选：click 的页面 Y 坐标"},
                        "clear": {"type": "boolean", "description": "fill 前是否清空原值（默认 true）"},
                        "press_enter": {"type": "boolean", "description": "fill 后是否按回车（默认 false）"},
                        "key": {"type": "string", "description": "press_key 按键名"},
                        "direction": {"type": "string", "enum": ["down", "up", "top", "bottom"], "description": "scroll 方向"},
                        "amount": {"type": "integer", "description": "scroll 像素距离（默认 600）"},
                        "script": {"type": "string", "description": "eval 要执行的 JavaScript 表达式"},
                        "path": {"type": "string", "description": "screenshot 保存路径（可选）"},
                        "full_page": {"type": "boolean", "description": "screenshot 是否截取整页"},
                        "ms": {"type": "integer", "description": "wait 毫秒数（上限 15000）"},
                        "timeout_sec": {"type": "integer", "description": "wait 等待选择器超时秒数"},
                    },
                    "required": ["action"],
                },
            },
        ])
    return specs


def _enum_val(v: Any) -> str:
    if v is None:
        return ""
    return str(getattr(v, "value", v)).strip().lower()


def _extract_dynamic_output(content_items: Any) -> str:
    if not content_items:
        return ""
    parts: list[str] = []
    for item in content_items:
        root = getattr(item, "root", item)
        txt = getattr(root, "text", None)
        if txt is None and isinstance(root, dict):
            txt = root.get("text")
        if txt:
            parts.append(str(txt))
        elif getattr(root, "type", "") == "inputImage" or (isinstance(root, dict) and root.get("type") == "inputImage"):
            parts.append("[图片]")
    return "\n".join(parts)


def _extract_mcp_result(result: Any, error: Any) -> str:
    if error is not None:
        msg = getattr(error, "message", None)
        return str(msg if msg is not None else error)
    if result is None:
        return ""
    parts: list[str] = []
    for c in (getattr(result, "content", None) or []):
        root = getattr(c, "root", c)
        txt = getattr(root, "text", None)
        if txt is None and isinstance(root, dict):
            txt = root.get("text")
        if txt:
            parts.append(str(txt))
    if parts:
        return "\n".join(parts)
    sc = getattr(result, "structured_content", None)
    if sc is not None:
        try:
            return json.dumps(sc, ensure_ascii=False)[:1600]
        except Exception:
            return str(sc)[:1600]
    return ""

