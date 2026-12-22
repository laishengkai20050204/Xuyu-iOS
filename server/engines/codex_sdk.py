"""OpenAI Codex SDK 引擎（openai-codex + codex app-server + Modelflare Responses API）。

专为 full 模式的 GPT / o 系列模型打造，通过官方 Codex Python SDK（0.179.0）托管
`codex app-server` 运行时，实现与 ClaudeSDKAgent 对齐的完整能力：
- 严格遵循 submit / query / stop 极简内部接口，零回调、零 SQLite/HTTP 依赖；
- 原生 thread 持久化续聊（thread_id + synced_ord 存入 agent_state，支持跨引擎切换增量桥接与
  thread/resume 失效自动回退 history 重建）；
- 按账号隔离 CODEX_HOME（<user_cwd>/.codex-xuyu），并通过 [shell_environment_policy] 剥离上游密钥；
- 通过 _AsyncToolCodexClient 将耗时的 dynamicTools 回调派发到独立线程池，不阻塞读循环，
  保证中途「停止」即时响应与多工具并行调用；
- 共享全局并发信号量与 _common.py 业务工具实现，与 claude-sdk 保持协议一致。

注：safe 受限模式账号仅展示并使用 claude-sdk（自动禁用宿主机 shell/文件暴露）。
"""
from __future__ import annotations

import asyncio
import json
import os
import re
import threading
import time
import traceback
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from typing import Any

from openai_codex.client import CodexClient, CodexConfig
from openai_codex.errors import TransportClosedError

from . import AgentEngine, AgentInput, AgentSnapshot, InputFile, is_openai_model
from backend.pricing import estimate_cost_usd, lookup_group_ratio
from ._common import (
    FORCE_STOP_AFTER,
    HISTORY_CHARS,
    MAX_CONCURRENT,
    MAX_RUNTIME,
    WORKDIR,
    build_ask_user_card,
    build_card_dict,
    build_emit_artifact_ref,
    build_system_instructions,
    fetch_url_text,
    fmt_size,
    format_missed_history,
    get_global_semaphore,
    order_openai_models,
    read_artifact_state_text,
    read_memory_text,
    short,
    strip_bash_wrapper,
    write_memory_text,
)
from .claude_sdk import modelflare_web_search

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
    "emit_card": "生成卡片",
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
}

CODEX_PRIMARY_ARG = {
    "fetch_url": "url",
    "web_search": "query",
    "search_conversations": "query",
    "recent_conversations": "limit",
    "read_conversation": "conversation",
    "task_detail": "conversation",
    "emit_artifact": "title",
    "emit_card": "title",
    "ask_user": "title",
    "read_artifact_state": "artifact_id",
    "update_memory": "summary",
    "save_memory": "content",
    "search_memory": "query",
    "delete_memory": "memory_id",
    "create_schedule": "name",
    "delete_schedule": "schedule_id",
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


def _build_dynamic_tool_specs() -> list[dict[str, Any]]:
    """声明注册到 Codex thread/start 的全部 Xuyu 动态工具（full 模式）。"""
    return [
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
            "name": "emit_card",
            "description": (
                "向用户端交付一张原生结构化卡片（metrics 指标网格 / key_value 键值摘要 / checklist 可勾选同步待办清单）。"
                "checklist 的勾选状态会自动实时同步到服务器。"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": {"type": "string", "description": "卡片标题"},
                    "card_type": {"type": "string", "description": "metrics / key_value / checklist"},
                    "items_json": {"type": "string", "description": "JSON 数组字符串"},
                    "scope": {"type": "string", "description": "session（默认）或 account"},
                    "artifact_id": {"type": "string", "description": "可选：填已有账号卡片 ID 以原地更新内容"},
                },
                "required": ["title", "items_json"],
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
            "name": "update_memory",
            "description": "兼容旧版：新增一条长期记忆（请优先使用 save_memory / delete_memory 管理单条记忆）。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "content": {"type": "string", "description": "精炼的记忆内容"},
                    "summary": {"type": "string", "description": "可选：简短更新说明"},
                },
                "required": ["content"],
            },
        },
    ]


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


@dataclass
class _CodexTaskState:
    task_id: str
    inp: AgentInput
    snapshot: AgentSnapshot
    client: _AsyncToolCodexClient | None = None
    runner: asyncio.Task | None = None
    thread_id: str | None = None
    turn_id: str | None = None
    stop_requested: bool = False
    auto_release: bool = False
    step_index: dict[str, int] = field(default_factory=dict)
    all_texts: list[str] = field(default_factory=list)
    final_texts: list[str] = field(default_factory=list)
    reasoning_seen: set[str] = field(default_factory=set)
    streaming_text: bool = False
    trace_seq: int = 0
    in_tokens: int = 0
    cached_tokens: int = 0
    out_tokens: int = 0
    reasoning_tokens: int = 0
    turns: int = 0
    step_base_cost_usd: float = 0.0


class CodexSDKEngine(AgentEngine):
    id = "codex-sdk"

    def __init__(self, inspector=None):
        self.inspector = inspector
        self._lock = threading.RLock()
        self._tasks: dict[str, _CodexTaskState] = {}

    def handles(self, model: str, tools_mode: str = "full") -> bool:
        if (tools_mode or "full").strip().lower() == "safe":
            return False
        s = (model or "").strip()
        return s.startswith(ALT_PREFIX) or s.startswith(PREFIX) or is_openai_model(s)

    @staticmethod
    def upstream_model(model: str) -> str:
        s = (model or "").strip()
        for pfx in (ALT_PREFIX, PREFIX, "claude-agent/"):
            if s.startswith(pfx):
                s = s[len(pfx):]
                break
        return s or os.getenv("XUYU_DEFAULT_MODEL") or "gpt-6.2-sol"

    def model_choices(self, tools_mode: str = "full") -> list[dict]:
        if (tools_mode or "full").strip().lower() == "safe":
            return []
        ids, default = order_openai_models()
        host = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
        group = "Codex Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
        return [
            {
                "id": PREFIX + m,
                "label": m,
                "agent": self.id,
                "group": group,
                "default": bool(default and m == default),
            }
            for m in ids
        ]

    # ---- 对外标准三方法：submit / query / stop ----

    async def submit(self, inp: AgentInput) -> str:
        sem = get_global_semaphore()
        task_id = "x_" + uuid.uuid4().hex[:16]
        queued = sem.locked()
        snap = AgentSnapshot(
            task_id=task_id,
            status="queued" if queued else "running",
            rev=1,
            progress=f"已有 {MAX_CONCURRENT} 个任务在跑，排队中…" if queued else "正在启动…",
            started_at=None if queued else time.time(),
        )
        rec = _CodexTaskState(task_id=task_id, inp=inp, snapshot=snap)
        with self._lock:
            self._tasks[task_id] = rec
        rec.runner = asyncio.create_task(self._run(rec))
        return task_id

    def query(self, task_id: str) -> AgentSnapshot | None:
        with self._lock:
            rec = self._tasks.get(task_id)
            return rec.snapshot.clone() if rec else None

    async def stop(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec or rec.snapshot.is_terminal:
                return
            rec.stop_requested = True
            rec.snapshot.progress = "正在停止…"
            rec.snapshot.rev += 1
            client = rec.client
            thread_id = rec.thread_id
            turn_id = rec.turn_id
            runner = rec.runner

        async def _force():
            await asyncio.sleep(FORCE_STOP_AFTER)
            with self._lock:
                still_alive = (self._tasks.get(task_id) is rec) and (not rec.snapshot.is_terminal)
                c = rec.client
            if not still_alive:
                return
            if c is not None:
                try:
                    await asyncio.to_thread(c.close)
                except BaseException:
                    pass
            if runner and not runner.done():
                runner.cancel()

        asyncio.create_task(_force())
        if client is not None and thread_id and turn_id:
            try:
                await asyncio.wait_for(asyncio.to_thread(client.turn_interrupt, thread_id, turn_id), 10)
            except BaseException:
                pass
        elif runner and not runner.done():
            runner.cancel()

    async def steer(self, task_id: str, text: str, files: list[InputFile] | None = None) -> bool:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec or rec.snapshot.is_terminal or rec.stop_requested:
                return False
            client = rec.client
            thread_id = rec.thread_id
            turn_id = rec.turn_id
        if client is None or not thread_id or not turn_id:
            return False

        parts: list[str] = []
        image_paths: list[str] = []
        if files:
            lines = ["[中途补充的文件（均已保存在工作区 inbox）]"]
            for f in files:
                dim = ""
                if f.meta.get("width") and f.meta.get("height"):
                    dim = f", {f.meta['width']}x{f.meta['height']}"
                lines.append(f"- {f.name} ({f.mime}, {fmt_size(f.size)}{dim}) -> 路径: {f.path}")
                if (f.mime or "").lower() in IMAGE_MIMES and os.path.isfile(f.path) and f.size <= MAX_IMAGE_BYTES:
                    image_paths.append(f.path)
            parts.append("\n".join(lines))
        cleaned = (text or "").strip()
        if cleaned:
            parts.append(cleaned)
        elif files:
            parts.append("请一并查看并处理上述文件。")
        body = "\n\n".join(parts).strip()
        if not body and not image_paths:
            return False

        input_items: list[dict[str, Any]] = []
        if body:
            input_items.append({"type": "text", "text": body})
        for ip in image_paths:
            input_items.append({"type": "localImage", "path": ip})

        try:
            await asyncio.wait_for(
                asyncio.to_thread(client.turn_steer, thread_id, turn_id, input_items),
                10,
            )
        except Exception as e:
            print(f"[codex-sdk] turn_steer 失败：{type(e).__name__}: {short(str(e), 160)}", flush=True)
            return False

        preview = short(cleaned or (files[0].name if files else "补充消息"), 80)
        def _note(r: _CodexTaskState):
            r.trace_seq += 1
            r.snapshot.trace.append({"id": f"n_{r.trace_seq}", "kind": "note", "text": f"已中途加入：{preview}"})
            r.snapshot.progress = "已收到补充，继续处理…"
        self._mutate(rec, _note)
        return True

    def release(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec:
                return
            if rec.snapshot.is_terminal:
                self._tasks.pop(task_id, None)
            else:
                rec.auto_release = True

    # ---- 快照变更工具 ----

    def _mutate(self, rec: _CodexTaskState, fn):
        with self._lock:
            fn(rec)
            rec.snapshot.rev += 1

    def _add_thinking(self, rec: _CodexTaskState, text: str, item_id: str | None = None):
        t = (text or "").strip()
        if not t:
            return

        def _op(r: _CodexTaskState):
            if item_id:
                if item_id in r.reasoning_seen:
                    return
                r.reasoning_seen.add(item_id)
            if r.snapshot.trace and r.snapshot.trace[-1].get("kind") == "thinking":
                r.snapshot.trace[-1]["text"] += "\n\n" + t
            else:
                r.trace_seq += 1
                r.snapshot.trace.append({"id": f"k{r.trace_seq}", "kind": "thinking", "text": t})
            r.snapshot.progress = "正在思考…"

        self._mutate(rec, _op)

    def _start_step(
        self,
        rec: _CodexTaskState,
        step_id: str | None,
        name: str,
        detail: str,
        inp_str: str,
        sub: bool = False,
        parent_id: str | None = None,
    ):
        def _op(r: _CodexTaskState):
            r.trace_seq += 1
            sid = step_id or f"s{r.trace_seq}"
            if sid in r.step_index:
                return
            r.streaming_text = False
            r.step_index[sid] = len(r.snapshot.trace)
            entry: dict[str, Any] = {
                "id": sid,
                "kind": "step",
                "name": name,
                "detail": detail or "",
                "input": (inp_str or "")[:2000],
                "sub": bool(sub),
                "result": None,
                "failed": False,
                "running": True,
            }
            if parent_id:
                entry["parent_id"] = str(parent_id)
            r.snapshot.trace.append(entry)
            lbl = _tool_label(name)
            r.snapshot.progress = f"正在用 {lbl}" + (f" · {short(detail, 36)}" if detail else "…")

        self._mutate(rec, _op)

    def _finish_step(self, rec: _CodexTaskState, step_id: str | None, text: str, failed: bool):
        def _op(r: _CodexTaskState):
            idx = r.step_index.get(step_id) if step_id else None
            if idx is None:
                for i in range(len(r.snapshot.trace) - 1, -1, -1):
                    it = r.snapshot.trace[i]
                    if it.get("kind") == "step" and it.get("result") is None:
                        idx = i
                        break
            if idx is not None and 0 <= idx < len(r.snapshot.trace):
                r.snapshot.trace[idx]["result"] = (text or "")[:1600]
                r.snapshot.trace[idx]["failed"] = bool(failed)
                r.snapshot.trace[idx]["running"] = False

        self._mutate(rec, _op)

    def _best_text(self, rec: _CodexTaskState) -> str:
        with self._lock:
            src = rec.final_texts if rec.final_texts else rec.all_texts
            return "\n\n".join(t.strip() for t in src if t.strip()).strip()

    def _reset_for_retry(self, rec: _CodexTaskState):
        def _op(r: _CodexTaskState):
            r.snapshot.trace.clear()
            r.snapshot.artifacts.clear()
            r.snapshot.cards.clear()
            r.snapshot.progress = "正在重建会话上下文…"
            r.all_texts.clear()
            r.final_texts.clear()
            r.reasoning_seen.clear()
            r.step_index.clear()
            r.streaming_text = False
            r.trace_seq = 0
            r.in_tokens = 0
            r.cached_tokens = 0
            r.out_tokens = 0
            r.reasoning_tokens = 0
            r.turns = 0
            r.step_base_cost_usd = 0.0
            r.thread_id = None
            r.turn_id = None

        self._mutate(rec, _op)

    def _finalize(self, rec: _CodexTaskState, status: str, content: str, error: str | None, stats: dict):
        def _op(r: _CodexTaskState):
            for it in r.snapshot.trace:
                if it.get("kind") == "step" and it.get("running"):
                    it["running"] = False
            if r.thread_id and r.inp.asst_ord and (status == "done" or (status == "stopped" and content)):
                base = dict(r.snapshot.state_update or r.inp.prior_state or {})
                base["thread_id"] = r.thread_id
                base["synced_ord"] = r.inp.asst_ord
                r.snapshot.state_update = base
            r.snapshot.status = status
            r.snapshot.content = content
            r.snapshot.error = error
            r.snapshot.stats = stats
            r.snapshot.progress = ""
            r.snapshot.finished_at = time.time()

        self._mutate(rec, _op)

    # ---- 系统提示词与输入构造 ----

    def _developer_instructions(self, rec: _CodexTaskState, skipped_mcp_notes: list[str] | None = None) -> str:
        others = (
            self.inspector.describe_tasks(user_id=rec.inp.user_id, current_task=rec.task_id, brief=True)
            if self.inspector
            else ""
        )
        return build_system_instructions(
            rec.inp,
            engine_kind="codex",
            others_brief=others,
            skipped_mcp_notes=skipped_mcp_notes,
        )

    def _build_turn_input(self, inp: AgentInput, has_thread: bool) -> list[dict[str, Any]]:
        parts: list[str] = []
        image_paths: list[str] = []

        if has_thread:
            missed = format_missed_history(inp.history, inp.prior_state.get("synced_ord"))
            if missed:
                parts.append(missed)

        if inp.artifact_updates:
            lines = ["[交互式 Artifact 的最新状态（已同步到服务器）]"]
            for u in inp.artifact_updates:
                st_str = json.dumps(u.get("state") or {}, ensure_ascii=False)
                if len(st_str) > 3000:
                    st_str = st_str[:3000] + "…"
                fp = f", file={u['file_path']}" if u.get("file_path") else ""
                sc = u.get("scope") or "session"
                lines.append(
                    f"- 「{u.get('title') or u.get('id')}」(id={u.get('id')}, scope={sc}, kind={u.get('kind')}, "
                    f"status={u.get('status')}, rev={u.get('state_rev')}{fp}): {st_str}"
                )
            parts.append("\n".join(lines))

        if inp.files:
            lines = ["[本轮用户附带的文件（均已保存在工作区 inbox）]"]
            for f in inp.files:
                dim = ""
                if f.meta.get("width") and f.meta.get("height"):
                    dim = f", {f.meta['width']}x{f.meta['height']}"
                lines.append(f"- {f.name} ({f.mime}, {fmt_size(f.size)}{dim}) -> 路径: {f.path}")
                if (f.mime or "").lower() in IMAGE_MIMES and os.path.isfile(f.path) and f.size <= MAX_IMAGE_BYTES:
                    image_paths.append(f.path)
            lines.append("请根据文件类型自行查看处理（图片已随本轮直接附上，其它文件可用命令/Python 解析）。")
            parts.append("\n".join(lines))

        text = (inp.text or "").strip()
        if text:
            parts.append(text)
        elif inp.files:
            parts.append("请查看并处理我发送的上述文件。")
        body = "\n\n".join(parts) or "你好"

        if not has_thread and inp.history:
            hist: list[str] = []
            total = 0
            for m in reversed(inp.history):
                c = (m.get("content") or "").strip()
                if not c:
                    continue
                total += len(c)
                if total > HISTORY_CHARS and hist:
                    break
                hist.append(f"{'用户' if m.get('role') == 'user' else '助手'}：{c}")
            if hist:
                body = (
                    "下面是这个对话之前的内容，供你接着聊：\n\n"
                    + "\n\n".join(reversed(hist))
                    + "\n\n---\n\n用户现在说：\n"
                    + body
                )

        items: list[dict[str, Any]] = [{"type": "text", "text": body}]
        for p in image_paths:
            items.append({"type": "localImage", "path": p})
        return items

    # ---- Xuyu 动态工具分发器 ----

    def _exec_dynamic_tool(self, rec: _CodexTaskState, tool_name: str, arguments: Any) -> tuple[str, bool]:
        inspector = self.inspector
        inp = rec.inp
        args = arguments if isinstance(arguments, dict) else {}
        cur_conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""

        try:
            if tool_name == "web_search":
                q = str(args.get("query") or "").strip()
                if not q:
                    return "搜索关键词不能为空。", False
                res = modelflare_web_search(q)
                failed = res.startswith("联网搜索失败") or res.startswith("联网搜索未配置")
                return res, not failed

            if tool_name == "fetch_url":
                return fetch_url_text(str(args.get("url") or ""), allow_private=True), True

            if tool_name == "search_conversations":
                if inspector is None:
                    return "当前未接入历史对话查询。", False
                return inspector.search_conversations(
                    user_id=inp.user_id,
                    query=str(args.get("query") or "").strip(),
                    limit=args.get("limit", 8),
                    exclude_conv_id=cur_conv_id,
                ), True

            if tool_name == "recent_conversations":
                if inspector is None:
                    return "当前未接入历史对话查询。", False
                return inspector.recent_conversations(
                    user_id=inp.user_id,
                    limit=args.get("limit", 10),
                    exclude_conv_id=cur_conv_id,
                ), True

            if tool_name == "read_conversation":
                if inspector is None:
                    return "当前未接入历史对话查询。", False
                return inspector.read_conversation(
                    user_id=inp.user_id,
                    conversation=str(args.get("conversation") or "").strip(),
                    offset=args.get("offset", 0),
                    limit=args.get("limit", 12),
                    from_end=bool(args.get("from_end", False)),
                ), True

            if tool_name == "list_tasks":
                if inspector is None:
                    return "当前未接入任务查询。", False
                return inspector.describe_tasks(user_id=inp.user_id, current_task=rec.task_id), True

            if tool_name == "task_detail":
                if inspector is None:
                    return "当前未接入任务查询。", False
                return inspector.task_detail(user_id=inp.user_id, key=str(args.get("conversation") or "").strip()), True

            if tool_name == "create_schedule":
                if inspector is None:
                    return "当前未接入定时任务服务。", False
                conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
                return inspector.create_schedule(
                    user_id=inp.user_id,
                    name=str(args.get("name") or "").strip(),
                    prompt=str(args.get("prompt") or "").strip(),
                    schedule_kind=str(args.get("schedule_kind") or "daily").strip(),
                    time_spec=str(args.get("time_spec") or "").strip(),
                    model=inp.model,
                    target_conv_id=conv_id,
                ), True

            if tool_name == "list_schedules":
                if inspector is None:
                    return "当前未接入定时任务服务。", False
                return inspector.list_schedules(user_id=inp.user_id), True

            if tool_name == "delete_schedule":
                if inspector is None:
                    return "当前未接入定时任务服务。", False
                return inspector.delete_schedule(
                    user_id=inp.user_id,
                    schedule_id=str(args.get("schedule_id") or "").strip(),
                ), True

            if tool_name == "emit_artifact":
                ref, msg = build_emit_artifact_ref(
                    inp,
                    file_path=str(args.get("file_path") or ""),
                    title=str(args.get("title") or ""),
                    kind=str(args.get("kind") or ""),
                    mode=str(args.get("mode") or ""),
                    scope=str(args.get("scope") or "session"),
                    artifact_id=str(args.get("artifact_id") or ""),
                    description=str(args.get("description") or ""),
                )
                if ref is None:
                    return msg, False
                self._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
                return msg, True

            if tool_name == "emit_card":
                card, msg = build_card_dict(
                    title=str(args.get("title") or "摘要"),
                    card_type=str(args.get("card_type") or "key_value"),
                    items_json=str(args.get("items_json") or "[]"),
                    scope=str(args.get("scope") or "session"),
                    artifact_id=str(args.get("artifact_id") or ""),
                )
                if card is None:
                    return msg, False
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
                return msg, True

            if tool_name == "ask_user":
                card, msg = build_ask_user_card(
                    title=str(args.get("title") or "请确认以下信息"),
                    fields_json=str(args.get("fields_json") or "[]"),
                    description=str(args.get("description") or ""),
                    submit_label=str(args.get("submit_label") or "提交并继续"),
                )
                if card is None:
                    return msg, False
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
                return msg, True

            if tool_name == "read_artifact_state":
                return read_artifact_state_text(inp, str(args.get("artifact_id") or ""))

            if tool_name == "read_memory":
                if inspector is not None:
                    return inspector.read_memories(user_id=inp.user_id)
                return read_memory_text(inp.memory_path)

            if tool_name == "search_memory":
                if inspector is None:
                    return "当前未接入记忆检索服务。", False
                return inspector.search_memory(
                    user_id=inp.user_id,
                    query=str(args.get("query") or "").strip(),
                    category=str(args.get("category") or "").strip(),
                )

            if tool_name == "save_memory":
                if not inp.memory_enabled:
                    return "当前账号已关闭长期记忆功能。", False
                if inp.memory_read_only:
                    return "临时对话中长期记忆为只读，无法写入。", False
                if inspector is None:
                    return "当前未接入记忆保存服务。", False
                conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
                return inspector.save_memory(
                    user_id=inp.user_id,
                    content=str(args.get("content") or ""),
                    category=str(args.get("category") or "profile"),
                    memory_id=str(args.get("memory_id") or ""),
                    source_conv_id=conv_id,
                )

            if tool_name == "delete_memory":
                if not inp.memory_enabled:
                    return "当前账号已关闭长期记忆功能。", False
                if inp.memory_read_only:
                    return "临时对话中长期记忆为只读，无法删除。", False
                if inspector is None:
                    return "当前未接入记忆删除服务。", False
                return inspector.delete_memory(
                    user_id=inp.user_id,
                    memory_id=str(args.get("memory_id") or "").strip(),
                )

            if tool_name == "update_memory":
                if not inp.memory_enabled:
                    return "当前账号已关闭长期记忆功能。", False
                if inp.memory_read_only:
                    return "临时对话中长期记忆为只读，无法写入。", False
                if inspector is not None:
                    conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
                    return inspector.save_memory(
                        user_id=inp.user_id,
                        content=str(args.get("content") or ""),
                        category="profile",
                        source_conv_id=conv_id,
                    )
                return write_memory_text(inp.memory_path, str(args.get("content") or ""))

            return f"未知的动态工具：{tool_name}", False
        except Exception as e:
            return f"工具 {tool_name} 执行失败：{type(e).__name__}: {e}", False

    def _make_approval_handler(self, rec: _CodexTaskState):
        def _handler(method: str, params: dict[str, Any] | None) -> dict[str, Any]:
            if method == "item/commandExecution/requestApproval":
                return {"decision": "accept"}
            if method == "item/fileChange/requestApproval":
                return {"decision": "accept"}
            if method == "item/tool/call":
                p = params or {}
                tname = str(p.get("tool") or "")
                targs = p.get("arguments")
                text, ok = self._exec_dynamic_tool(rec, tname, targs)
                return {
                    "contentItems": [{"type": "inputText", "text": text}],
                    "success": bool(ok),
                }
            return {}

        return _handler

    # ---- 主执行循环（含 thread/resume 失效自动降级重建） ----

    def _resolve_effort(self, raw_effort: str) -> str:
        eff = (raw_effort or DEFAULT_EFFORT).strip().lower()
        if eff == "off":
            return "none"
        if eff in VALID_EFFORTS:
            return eff
        return "high"

    async def _run(self, rec: _CodexTaskState):
        sem = get_global_semaphore()
        inp = rec.inp
        model_id = self.upstream_model(inp.model)
        base_root = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "https://modelflare.dev").rstrip("/")
        base_url = base_root if base_root.endswith("/v1") else (base_root + "/v1")
        api_key = os.getenv("OPENAI_API_KEY") or os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
        if not api_key:
            self._finalize(rec, "error", "", "未配置上游 API 密钥（OPENAI_API_KEY / ANTHROPIC_AUTH_TOKEN）。", {})
            self._maybe_auto_release(rec)
            return

        cwd = inp.cwd or WORKDIR
        os.makedirs(cwd, exist_ok=True)
        codex_home = os.path.join(cwd, ".codex-xuyu")
        effort = self._resolve_effort(inp.effort)
        prior_tid = inp.prior_state.get("thread_id")

        try:
            async with sem:
                if rec.stop_requested:
                    self._finalize(rec, "stopped", "", None, {})
                    return
                t0 = time.time()
                self._mutate(rec, lambda r: (
                    setattr(r.snapshot, "status", "running"),
                    setattr(r.snapshot, "progress", "正在思考…"),
                    setattr(r.snapshot, "started_at", r.snapshot.started_at or t0),
                ))

                skipped_notes = await asyncio.to_thread(_write_codex_config, codex_home, base_url, inp.custom_mcp_servers)
                cfg = CodexConfig(
                    cwd=cwd,
                    env={
                        "CODEX_HOME": codex_home,
                        CODEX_API_KEY_ENV: api_key,
                    },
                )
                dev_instructions = self._developer_instructions(rec, skipped_mcp_notes=skipped_notes)
                dynamic_tools = _build_dynamic_tool_specs()

                attempts = [prior_tid, None] if prior_tid else [None]
                for attempt_idx, cur_tid in enumerate(attempts):
                    client = _AsyncToolCodexClient(config=cfg, approval_handler=self._make_approval_handler(rec))
                    with self._lock:
                        rec.client = client
                    try:
                        await asyncio.to_thread(client.start)
                        await asyncio.to_thread(client.initialize)

                        can_fallback = bool(cur_tid and attempt_idx == 0)
                        try:
                            if cur_tid:
                                resume_params = {
                                    "model": model_id,
                                    "cwd": cwd,
                                    "approvalPolicy": "never",
                                    "sandbox": "danger-full-access",
                                    "developerInstructions": dev_instructions,
                                }
                                resp = None
                                for w_try in range(4):
                                    try:
                                        resp = await asyncio.to_thread(
                                            client.thread_resume,
                                            cur_tid,
                                            resume_params,
                                        )
                                        break
                                    except Exception as we:
                                        if (
                                            w_try < 3
                                            and not rec.stop_requested
                                            and "active writer" in str(we).lower()
                                        ):
                                            await asyncio.sleep(0.6 * (w_try + 1))
                                            continue
                                        raise
                                assert resp is not None
                                active_tid = resp.thread.id
                            else:
                                resp = await asyncio.to_thread(
                                    client.thread_start,
                                    {
                                        "model": model_id,
                                        "cwd": cwd,
                                        "approvalPolicy": "never",
                                        "sandbox": "danger-full-access",
                                        "developerInstructions": dev_instructions,
                                        "dynamicTools": dynamic_tools,
                                    },
                                )
                                active_tid = resp.thread.id
                        except Exception as te:
                            if can_fallback and not rec.stop_requested:
                                print(
                                    f"[codex-sdk] thread_resume {cur_tid} 失败（{type(te).__name__}: {short(str(te), 140)}），自动回退新建 thread",
                                    flush=True,
                                )
                                self._reset_for_retry(rec)
                                continue
                            raise

                        with self._lock:
                            rec.thread_id = active_tid
                        self._mutate(rec, lambda r: setattr(r.snapshot, "state_update", {**r.inp.prior_state, "thread_id": active_tid}))

                        turn_input = self._build_turn_input(inp, has_thread=bool(cur_tid))
                        turn_params: dict[str, Any] = {"model": model_id, "effort": effort}
                        if effort != "none":
                            turn_params["summary"] = "detailed"

                        started = await asyncio.to_thread(client.turn_start, active_tid, turn_input, turn_params)
                        turn_id = started.turn.id
                        with self._lock:
                            rec.turn_id = turn_id

                        retry_fresh = await asyncio.wait_for(
                            self._consume_turn(rec, client, turn_id, model_id, t0, can_fallback=can_fallback),
                            MAX_RUNTIME,
                        )
                        if retry_fresh and not rec.stop_requested:
                            print(f"[codex-sdk] thread {cur_tid} 运行前异常，自动基于历史上下文重建 thread", flush=True)
                            self._reset_for_retry(rec)
                            continue
                        return
                    except asyncio.CancelledError:
                        raise
                    except asyncio.TimeoutError:
                        raise
                    except Exception as e:
                        if cur_tid and attempt_idx == 0 and not rec.stop_requested and not rec.snapshot.trace and not rec.all_texts:
                            print(
                                f"[codex-sdk] resume {cur_tid} 异常（{type(e).__name__}: {short(str(e), 140)}），自动降级新建 thread",
                                flush=True,
                            )
                            self._reset_for_retry(rec)
                            continue
                        if rec.stop_requested:
                            self._finalize(rec, "stopped", self._best_text(rec), None, self._build_stats(rec, model_id, t0))
                        else:
                            err_msg = f"{type(e).__name__}: {e}"
                            print(f"[codex-sdk] 任务失败：{err_msg}\n{traceback.format_exc()}", flush=True)
                            self._finalize(rec, "error", self._best_text(rec), short(err_msg, 500), self._build_stats(rec, model_id, t0))
                        return
                    finally:
                        with self._lock:
                            rec.client = None
                        try:
                            await asyncio.shield(asyncio.wait_for(asyncio.to_thread(client.close), 5))
                        except BaseException:
                            try:
                                client.close()
                            except BaseException:
                                pass
        except asyncio.CancelledError:
            self._finalize(rec, "stopped", self._best_text(rec), None, {})
        except asyncio.TimeoutError:
            self._finalize(rec, "error", self._best_text(rec), f"超过最长运行时间 {MAX_RUNTIME // 60} 分钟", {})
        finally:
            self._maybe_auto_release(rec)

    def _maybe_auto_release(self, rec: _CodexTaskState):
        with self._lock:
            if rec.auto_release and rec.snapshot.is_terminal:
                self._tasks.pop(rec.task_id, None)

    def _build_stats(self, rec: _CodexTaskState, model_id: str, t0: float) -> dict[str, Any]:
        with self._lock:
            in_tok = rec.in_tokens
            cached_tok = rec.cached_tokens
            out_tok = rec.out_tokens
            reasoning_tok = rec.reasoning_tokens
            turns = rec.turns or 1
            base_cost = rec.step_base_cost_usd
        if base_cost > 0.0:
            _, ratio = lookup_group_ratio(model_id)
            cost_usd = round(base_cost * ratio, 6)
        else:
            cost_usd = estimate_cost_usd(
                model_id,
                input_tokens=in_tok,
                cached_input_tokens=cached_tok,
                output_tokens=out_tok,
                cached_included_in_input=True,
                context_tokens=in_tok // max(1, turns),
            )
        out: dict[str, Any] = {
            "duration_ms": int((time.time() - t0) * 1000),
            "turns": turns,
            "input_tokens": in_tok,
            "cached_input_tokens": cached_tok,
            "output_tokens": out_tok,
            "reasoning_tokens": reasoning_tok,
            "cost_usd": cost_usd,
            "cost_estimated": True,
            "pricing_provider": "modelflare-v2",
            "model": model_id,
        }
        if base_cost > 0.0:
            out["base_cost_usd"] = round(base_cost, 6)
        return out

    async def _consume_turn(
        self,
        rec: _CodexTaskState,
        client: _AsyncToolCodexClient,
        turn_id: str,
        model_id: str,
        t0: float,
        can_fallback: bool = False,
    ) -> bool:
        client.register_turn_notifications(turn_id)
        try:
            while True:
                try:
                    notif = await asyncio.to_thread(client.next_turn_notification, turn_id)
                except TransportClosedError:
                    if rec.stop_requested:
                        self._finalize(rec, "stopped", self._best_text(rec), None, self._build_stats(rec, model_id, t0))
                        return False
                    raise

                method = notif.method
                payload = notif.payload

                if method in ("item/reasoning/summaryPartAdded", "item/reasoning/summaryTextDelta"):
                    self._mutate(rec, lambda r: setattr(r.snapshot, "progress", "正在思考…"))
                elif method == "item/agentMessage/delta":
                    if not rec.streaming_text:
                        def _mark_stream(r: _CodexTaskState):
                            r.streaming_text = True
                            r.snapshot.progress = "正在输出回复…"
                        self._mutate(rec, _mark_stream)
                elif method == "item/started":
                    it = getattr(payload.item, "root", payload.item)
                    self._handle_item_started(rec, it)
                elif method == "item/completed":
                    it = getattr(payload.item, "root", payload.item)
                    self._handle_item_completed(rec, it)
                elif method == "thread/tokenUsage/updated":
                    last = payload.token_usage.last
                    s_in = int(getattr(last, "input_tokens", 0) or 0)
                    s_cached = int(getattr(last, "cached_input_tokens", 0) or 0)
                    s_out = int(getattr(last, "output_tokens", 0) or 0)
                    s_reason = int(getattr(last, "reasoning_output_tokens", 0) or 0)
                    step_base = estimate_cost_usd(
                        model_id,
                        input_tokens=s_in,
                        cached_input_tokens=s_cached,
                        output_tokens=s_out,
                        cached_included_in_input=True,
                        context_tokens=s_in,
                        apply_group_ratio=False,
                    )
                    with self._lock:
                        rec.turns += 1
                        rec.in_tokens += s_in
                        rec.cached_tokens += s_cached
                        rec.out_tokens += s_out
                        rec.reasoning_tokens += s_reason
                        rec.step_base_cost_usd += step_base
                elif method == "turn/completed":
                    turn = payload.turn
                    status = _enum_val(turn.status)
                    stats = self._build_stats(rec, model_id, t0)
                    if rec.stop_requested or status == "interrupted":
                        self._finalize(rec, "stopped", self._best_text(rec), None, stats)
                        return False
                    if status == "failed":
                        err_obj = getattr(turn, "error", None)
                        err_txt = getattr(err_obj, "message", None) or (str(err_obj) if err_obj else "Codex 运行失败")
                        if (
                            can_fallback
                            and not rec.snapshot.trace
                            and not rec.all_texts
                            and re.search(r"thread|resume|not found|session", str(err_txt), re.I)
                        ):
                            return True
                        self._finalize(rec, "error", self._best_text(rec), short(str(err_txt), 500), stats)
                        return False
                    self._finalize(rec, "done", self._best_text(rec), None, stats)
                    return False
        finally:
            try:
                client.unregister_turn_notifications(turn_id)
            except Exception:
                pass

    def _handle_item_started(self, rec: _CodexTaskState, it: Any):
        itype = getattr(it, "type", "")
        iid = getattr(it, "id", None)
        if itype == "commandExecution":
            raw_cmd = str(getattr(it, "command", "") or "")
            disp_cmd = strip_bash_wrapper(raw_cmd)
            self._start_step(rec, iid, "Bash", short(disp_cmd, 200), json.dumps({"command": disp_cmd}, ensure_ascii=False))
        elif itype == "fileChange":
            changes = getattr(it, "changes", None) or []
            paths = [str(getattr(ch, "path", "") or "") for ch in changes if getattr(ch, "path", None)]
            det = short(", ".join(paths), 200)
            self._start_step(rec, iid, "Edit", det, json.dumps({"files": paths}, ensure_ascii=False))
        elif itype == "dynamicToolCall":
            tname = str(getattr(it, "tool", "") or "工具")
            targs = getattr(it, "arguments", None)
            det = _step_detail(tname, targs)
            inp_str = json.dumps(targs, ensure_ascii=False) if targs else ""
            self._start_step(rec, iid, tname, det, inp_str)
        elif itype == "mcpToolCall":
            srv = str(getattr(it, "server", "") or "")
            tname = str(getattr(it, "tool", "") or "工具")
            full_name = f"mcp__{srv}__{tname}" if srv else tname
            targs = getattr(it, "arguments", None)
            det = _step_detail(tname, targs)
            inp_str = json.dumps(targs, ensure_ascii=False) if targs else ""
            self._start_step(rec, iid, full_name, det, inp_str)
        elif itype == "webSearch":
            q = str(getattr(it, "query", "") or "")
            self._start_step(rec, iid, "web_search", short(q, 200), json.dumps({"query": q}, ensure_ascii=False))
        elif itype == "collabAgentToolCall":
            tool_kind = _enum_val(getattr(it, "tool", None)) or ""
            prompt = str(getattr(it, "prompt", "") or "").strip()
            model = str(getattr(it, "model", "") or "").strip()
            receivers = list(getattr(it, "receiver_thread_ids", None) or [])
            step_name = "Agent" if (not tool_kind or tool_kind == "spawnagent") else f"Agent.{tool_kind}"
            det = short(prompt, 160) if prompt else (f"{tool_kind} ({len(receivers)})" if receivers else (tool_kind or "子代理"))
            inp_str = json.dumps(
                {
                    "tool": tool_kind or "spawnAgent",
                    "prompt": short(prompt, 1200),
                    "model": model,
                    "receivers": receivers,
                },
                ensure_ascii=False,
            )
            self._start_step(rec, iid, step_name, det, inp_str)
        elif itype == "subAgentActivity":
            agent_tid = str(getattr(it, "agent_thread_id", "") or "")
            agent_path = str(getattr(it, "agent_path", "") or "")
            kind_str = _enum_val(getattr(it, "kind", None)) or ""
            model = str(getattr(it, "model", "") or "").strip()
            det = short(f"{agent_path} · {kind_str}".strip(" ·"), 160)
            inp_str = json.dumps(
                {"agent_path": agent_path, "kind": kind_str, "model": model},
                ensure_ascii=False,
            )
            self._start_step(rec, iid, "SubAgentActivity", det, inp_str, sub=True, parent_id=agent_tid or None)

    def _handle_item_completed(self, rec: _CodexTaskState, it: Any):
        itype = getattr(it, "type", "")
        iid = getattr(it, "id", None)
        if itype == "reasoning":
            parts = [str(x).strip() for x in (getattr(it, "summary", None) or []) if str(x).strip()]
            if not parts:
                parts = [str(x).strip() for x in (getattr(it, "content", None) or []) if str(x).strip()]
            if parts:
                self._add_thinking(rec, "\n".join(parts), item_id=iid)
        elif itype == "commandExecution":
            out = str(getattr(it, "aggregated_output", "") or "")
            exit_code = getattr(it, "exit_code", None)
            status = _enum_val(getattr(it, "status", None))
            failed = status in ("failed", "declined") or (exit_code is not None and exit_code != 0)
            if exit_code not in (None, 0) and "Exit code" not in out:
                out = (f"Exit code {exit_code}\n" + out).strip()
            self._finish_step(rec, iid, out.strip() or "（无输出）", failed=failed)
        elif itype == "fileChange":
            status = _enum_val(getattr(it, "status", None))
            changes = getattr(it, "changes", None) or []
            paths = [str(getattr(ch, "path", "") or "") for ch in changes if getattr(ch, "path", None)]
            failed = status in ("failed", "declined")
            txt = f"已更新：{', '.join(paths)}" if (not failed and paths) else f"状态：{status or 'done'}"
            self._finish_step(rec, iid, txt, failed=failed)
        elif itype == "dynamicToolCall":
            out = _extract_dynamic_output(getattr(it, "content_items", None))
            status = _enum_val(getattr(it, "status", None))
            success = getattr(it, "success", None)
            failed = (status == "failed") or (success is False)
            self._finish_step(rec, iid, out, failed=failed)
        elif itype == "mcpToolCall":
            out = _extract_mcp_result(getattr(it, "result", None), getattr(it, "error", None))
            status = _enum_val(getattr(it, "status", None))
            failed = (status == "failed") or (getattr(it, "error", None) is not None)
            self._finish_step(rec, iid, out, failed=failed)
        elif itype == "webSearch":
            q = str(getattr(it, "query", "") or "")
            self._finish_step(rec, iid, q, failed=False)
        elif itype == "collabAgentToolCall":
            agents_states = getattr(it, "agents_states", None) or {}
            lines: list[str] = []
            if isinstance(agents_states, dict):
                for tid, st_obj in agents_states.items():
                    st_val = _enum_val(getattr(st_obj, "status", None)) or ""
                    msg_val = str(getattr(st_obj, "message", "") or "").strip()
                    label = st_val or "done"
                    if msg_val:
                        lines.append(f"[{label}] {short(msg_val, 300)}")
                    else:
                        lines.append(f"[{label}] {str(tid)[:12]}")
            status = _enum_val(getattr(it, "status", None))
            failed = status == "failed"
            summary = "\n".join(lines).strip() or (status or "completed")
            self._finish_step(rec, iid, summary, failed=failed)
        elif itype == "subAgentActivity":
            kind_str = _enum_val(getattr(it, "kind", None)) or "completed"
            self._finish_step(rec, iid, kind_str, failed=False)
        elif itype == "agentMessage":
            txt = str(getattr(it, "text", "") or "").strip()
            phase = _enum_val(getattr(it, "phase", None))
            if txt:
                def _add_msg(r: _CodexTaskState):
                    r.all_texts.append(txt)
                    if phase == "final_answer":
                        r.final_texts.append(txt)
                        r.snapshot.progress = "正在整理回复…"
                self._mutate(rec, _add_msg)
