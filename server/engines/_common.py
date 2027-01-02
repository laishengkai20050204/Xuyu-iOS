"""双智能体引擎（codex-sdk / claude-sdk）共享基础设施。

集中维护：
- 全局共享并发信号量（防止 3.6GB 宿主机上多引擎叠加超发子进程）；
- 带锁的上游模型缓存与 OpenAI/GPT 默认模型置顶排序；
- SSRF URL 防护（兼容本机 Mihomo 198.18.0.0/15 Fake-IP 域名解析，同时拦截元数据/回环/私网地址）；
- 统一系统提示词构造、跨引擎增量历史桥接、以及 emit_artifact / emit_ui / ask_user /
  read_artifact_state / MEMORY.md 纯业务构建函数，杜绝三引擎协议漂移。
"""
from __future__ import annotations

import asyncio
import ipaddress
import json
import os
import re
import shlex
import socket
import threading
import time
import urllib.error
import urllib.request
import uuid
from typing import Any
from urllib.parse import urlsplit

from . import AgentInput, ArtifactRef, is_openai_model

WORKDIR = os.getenv("CLAUDE_WORKDIR") or os.path.expanduser("~")
MAX_CONCURRENT = int(os.getenv("XUYU_CLAUDE_MAX", "2"))
EFFORT = os.getenv("XUYU_CLAUDE_EFFORT", "high")
FORCE_STOP_AFTER = int(os.getenv("XUYU_FORCE_STOP_AFTER", "45"))
MAX_RUNTIME = int(os.getenv("XUYU_MAX_RUNTIME", "7200"))
SEARCH_MODEL = os.getenv("XUYU_SEARCH_MODEL", "gpt-6.2-sol")
SEARCH_FALLBACK_MODEL = os.getenv("XUYU_SEARCH_FALLBACK_MODEL", "gemini-3.5-flash-lite")
HISTORY_CHARS = 60000

_sem_lock = threading.Lock()
_sem_by_loop: dict[int, asyncio.Semaphore] = {}


def get_global_semaphore() -> asyncio.Semaphore:
    """返回当前事件循环下所有引擎共享的全局并发信号量。"""
    loop = asyncio.get_running_loop()
    key = id(loop)
    with _sem_lock:
        sem = _sem_by_loop.get(key)
        if sem is None:
            # 防止测试创建大量短命循环时字典膨胀
            if len(_sem_by_loop) > 8:
                _sem_by_loop.clear()
            sem = asyncio.Semaphore(MAX_CONCURRENT)
            _sem_by_loop[key] = sem
        return sem


# ---- 文本与路径小工具 ----

def short(s: Any, n: int) -> str:
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def fmt_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / (1024 * 1024):.1f} MB"


_BOLD_LINE_RE = re.compile(r"\*\*([^\n*]+?)\*\*")
_ATX_HEADING_RE = re.compile(r"(?m)^[ \t]{0,3}#{1,6}[ \t]+")
_STRAY_BOLD_START_RE = re.compile(r"(?m)^[ \t]*\*\*[ \t]*")
_STRAY_BOLD_END_RE = re.compile(r"[ \t]*\*\*[ \t]*$", re.M)
_MULTI_NL_RE = re.compile(r"\n{3,}")


def clean_thinking_text(text: str) -> str:
    """清理思考过程摘要与中间说明中的裸 `**` 粗体符号及 ATX `#` 标题前缀。"""
    s = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    if not s.strip():
        return ""
    s = _BOLD_LINE_RE.sub(r"\1", s)
    s = _ATX_HEADING_RE.sub("", s)
    s = _STRAY_BOLD_START_RE.sub("", s)
    s = _STRAY_BOLD_END_RE.sub("", s)
    s = _MULTI_NL_RE.sub("\n\n", s)
    return s.strip()


def is_within_dir(path: str, base_dir: str) -> bool:
    if not path or not base_dir:
        return False
    rp = os.path.realpath(path)
    rb = os.path.realpath(base_dir)
    return rp == rb or rp.startswith(rb + os.sep)


_BASH_WRAPPER_RE = re.compile(r"^(?:/usr/bin/|/bin/)?(?:ba|z|da)?sh\s+-[a-zA-Z]*c\s+(.+)$", re.S)


def strip_bash_wrapper(cmd: str) -> str:
    """剥掉 Codex 常见的 `/bin/bash -lc ...` 外壳，让手机端步骤条更简洁。"""
    s = (cmd or "").strip()
    try:
        parts = shlex.split(s)
        if len(parts) == 3 and os.path.basename(parts[0]) in ("bash", "sh", "zsh", "dash") and re.fullmatch(r"-[a-zA-Z]*c", parts[1]):
            return parts[2].strip() or s
    except ValueError:
        pass
    m = _BASH_WRAPPER_RE.match(s)
    if m:
        rest = m.group(1).strip()
        if len(rest) >= 2 and rest[0] == rest[-1] and rest[0] in ("'", '"'):
            return rest[1:-1].strip() or s
        return rest or s
    return s


# ---- 上游模型缓存（带锁，避免并发冷缓存雪崩） ----

_models_lock = threading.Lock()
_models_cache: dict[str, Any] = {"at": 0.0, "list": []}
NOT_CHAT = re.compile(r"image|banana|video|[itr]2v|kling|seedance|^wan\d|happyhorse|auto-review|embed|tts|whisper", re.I)
NOT_WORKING = re.compile(r"^grok-|-\d{6}$", re.I)
NOT_WORKING_IDS = {
    "MiniMax-H3", "gpt-5.5", "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8",
    "gemini-3.8-flash-high", "gemini-4-argon", "minimax-m3.1-flash",
}


def upstream_models() -> list[str]:
    now = time.time()
    if now - _models_cache["at"] < 600 and _models_cache["list"]:
        return list(_models_cache["list"])
    with _models_lock:
        if time.time() - _models_cache["at"] < 600 and _models_cache["list"]:
            return list(_models_cache["list"])
        base = (os.getenv("ANTHROPIC_BASE_URL") or os.getenv("OPENAI_BASE_URL") or "https://api.anthropic.com").rstrip("/")
        if base.endswith("/v1"):
            base = base[:-3]
        token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or os.getenv("OPENAI_API_KEY") or ""
        ids: list[str] = []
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
            print(f"[models] 读取上游模型列表失败：{type(e).__name__}", flush=True)
        if ids:
            _models_cache["at"] = time.time()
            _models_cache["list"] = ids
            return list(ids)
        return list(_models_cache["list"])


def order_openai_models() -> tuple[list[str], str]:
    """返回排序后的 GPT/o 模型列表（默认模型置顶）与默认模型 ID。"""
    ids = [m for m in upstream_models() if is_openai_model(m)]
    default = (os.getenv("XUYU_DEFAULT_MODEL") or "").strip()
    if default and default in ids:
        rest = sorted([m for m in ids if m != default], reverse=True)
        return [default] + rest, default
    ids.sort(reverse=True)
    return ids, default


# ---- SSRF 防护（兼容本机 Mihomo Fake-IP 198.18.0.0/15） ----

_ALWAYS_BLOCKED_NETS = (
    ipaddress.ip_network("0.0.0.0/8"),
    ipaddress.ip_network("169.254.0.0/16"),   # AWS/GCP/腾讯云元数据与链路本地
    ipaddress.ip_network("224.0.0.0/4"),      # 组播
    ipaddress.ip_network("240.0.0.0/4"),      # 保留
    ipaddress.ip_network("::/128"),
    ipaddress.ip_network("fe80::/10"),
    ipaddress.ip_network("ff00::/8"),
)

_PRIVATE_NETS = (
    ipaddress.ip_network("127.0.0.0/8"),      # 回环
    ipaddress.ip_network("10.0.0.0/8"),       # RFC1918
    ipaddress.ip_network("172.16.0.0/12"),    # RFC1918
    ipaddress.ip_network("192.168.0.0/16"),   # RFC1918
    ipaddress.ip_network("100.64.0.0/10"),    # CGNAT / 内网隧道
    ipaddress.ip_network("::1/128"),
    ipaddress.ip_network("fc00::/7"),         # IPv6 ULA
)

_FAKE_IP_NET = ipaddress.ip_network("198.18.0.0/15")

_BLOCKED_HOST_EXACT = {
    "localhost",
    "localhost.localdomain",
    "ip6-localhost",
    "ip6-loopback",
    "metadata.google.internal",
    "metadata.goog",
    "metadata.tencentyun.com",
    "instance-data",
}


def _check_ip(ip_obj: ipaddress.IPv4Address | ipaddress.IPv6Address, *, allow_private: bool, is_literal: bool) -> str | None:
    if isinstance(ip_obj, ipaddress.IPv6Address) and ip_obj.ipv4_mapped is not None:
        ip_obj = ip_obj.ipv4_mapped
    for net in _ALWAYS_BLOCKED_NETS:
        if ip_obj in net:
            return f"拒绝访问受限地址（{ip_obj}）。"
    if not allow_private:
        for net in _PRIVATE_NETS:
            if ip_obj in net:
                return f"安全模式下禁止访问本机或内网地址（{ip_obj}）。"
        # 直接填写裸 Fake-IP 拒绝；但域名经本机代理 DNS 解析落入 198.18.0.0/15 允许放行
        if is_literal and ip_obj in _FAKE_IP_NET:
            return f"安全模式下禁止访问保留网段地址（{ip_obj}）。"
    return None


def validate_url_target(url: str, *, allow_private: bool = False) -> tuple[bool, str]:
    """校验出站 URL，拦截云元数据地址；safe 模式额外拦截回环与私网地址。"""
    u = (url or "").strip()
    p = urlsplit(u)
    if p.scheme.lower() not in ("http", "https"):
        return False, "URL 必须以 http:// 或 https:// 开头。"
    host = (p.hostname or "").strip().lower().rstrip(".")
    if not host:
        return False, "URL 缺少有效主机名。"

    if host in ("metadata.google.internal", "metadata.goog", "metadata.tencentyun.com", "instance-data"):
        return False, f"拒绝访问云元数据主机（{host}）。"

    if not allow_private:
        if host in _BLOCKED_HOST_EXACT or host.endswith((".localhost", ".local", ".internal")):
            return False, f"安全模式下禁止访问本机或内网主机（{host}）。"

    # 若主机本身是 IP 字面量，直接校验
    try:
        lit_ip = ipaddress.ip_address(host)
    except ValueError:
        lit_ip = None

    if lit_ip is not None:
        err = _check_ip(lit_ip, allow_private=allow_private, is_literal=True)
        return (False, err) if err else (True, "")

    port = p.port or (443 if p.scheme.lower() == "https" else 80)
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except socket.gaierror:
        # 代理环境下极少数域名仅在远端解析；已排除本地/元数据域名，放行给代理
        return True, ""
    except Exception as e:
        return False, f"解析主机失败：{e}"

    for info in infos:
        addr_str = info[4][0]
        try:
            ip_obj = ipaddress.ip_address(addr_str.split("%", 1)[0])
        except ValueError:
            continue
        err = _check_ip(ip_obj, allow_private=allow_private, is_literal=False)
        if err:
            return False, err
    return True, ""


class _SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    def __init__(self, allow_private: bool = False):
        super().__init__()
        self.allow_private = allow_private

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        ok, err = validate_url_target(newurl, allow_private=self.allow_private)
        if not ok:
            raise urllib.error.URLError(err)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def safe_urlopen(req: urllib.request.Request, *, timeout: float = 18.0, allow_private: bool = False):
    ok, err = validate_url_target(req.full_url, allow_private=allow_private)
    if not ok:
        raise ValueError(err)
    opener = urllib.request.build_opener(_SafeRedirectHandler(allow_private=allow_private))
    return opener.open(req, timeout=timeout)


def fetch_url_text(url: str, *, allow_private: bool = False) -> str:
    u = (url or "").strip()
    ok, err = validate_url_target(u, allow_private=allow_private)
    if not ok:
        return err
    req = urllib.request.Request(
        u,
        headers={
            "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) XuyuAgent/2.7",
            "Accept": "text/html,application/json,text/plain,*/*",
        },
    )
    try:
        with safe_urlopen(req, timeout=18, allow_private=allow_private) as resp:
            ctype = resp.headers.get("Content-Type", "")
            raw = resp.read(200_000)
            text = raw.decode("utf-8", errors="replace")
            if "html" in ctype.lower():
                text = re.sub(r"<script[\s\S]*?</script>", " ", text, flags=re.I)
                text = re.sub(r"<style[\s\S]*?</style>", " ", text, flags=re.I)
                text = re.sub(r"<[^>]+>", " ", text)
                text = re.sub(r"\s+", " ", text).strip()
            if len(text) > 20000:
                text = text[:20000] + "\n…（正文已截断）"
            return text or "（页面内容为空）"
    except urllib.error.HTTPError as e:
        return f"抓取网页失败：HTTP {e.code}"
    except Exception as e:
        return f"抓取网页失败：{type(e).__name__}: {e}"


# ---- 跨引擎增量历史桥接 ----

def format_missed_history(history: list[dict], synced_ord: int | None, char_budget: int = 24000) -> str:
    """当用户中途切换引擎再切回原引擎时，把中间缺失的对话轮次格式化为桥接上下文。"""
    if not synced_ord or synced_ord <= 0 or not history:
        return ""
    missed = [m for m in history if int(m.get("ord") or 0) > synced_ord and (m.get("content") or "").strip()]
    if not missed:
        return ""
    selected: list[str] = []
    total = 0
    for m in reversed(missed):
        c = (m.get("content") or "").strip()
        total += len(c)
        if total > char_budget and selected:
            break
        selected.append(f"{'用户' if m.get('role') == 'user' else '助手'}：{c}")
    if not selected:
        return ""
    return (
        "[此前你暂停期间，用户在本对话中使用其他模型进行了以下补充交流，请无缝衔接上下文]\n\n"
        + "\n\n".join(reversed(selected))
        + "\n\n---"
    )


# ---- 统一系统提示词 ----

def build_system_instructions(
    inp: AgentInput,
    *,
    engine_kind: str,
    others_brief: str = "",
    skipped_mcp_notes: list[str] | None = None,
) -> str:
    """三引擎统一的系统指令构造器（engine_kind: 'claude' | 'codex' | 'openai'）。"""
    is_safe = (inp.tools_mode == "safe")
    is_local = (not is_safe) and (inp.execution_mode == "local")
    tp = "mcp__xuyu__" if engine_kind == "claude" else ""
    fetch_tool = "WebFetch" if engine_kind == "claude" else "fetch_url"

    dev = (inp.client_device or "").strip().lower()
    if dev == "desktop":
        device_line = (
            "当前用户设备：电脑端（Desktop 宽屏）。回复与 HTML/SVG 工件可充分利用宽屏空间，"
            "适度使用多栏看板、横向对比卡片或宽表格。"
        )
    elif dev == "pad":
        device_line = (
            "当前用户设备：平板端（iPad 中等屏幕）。回复与 HTML/SVG 工件建议使用紧凑两栏或自适应布局，"
            "兼顾触控点击面积与信息密度。"
        )
    else:
        device_line = (
            "当前用户设备：手机端（iPhone 竖屏窄屏）。回复与 HTML/SVG 工件请优先移动端单列紧凑排版，"
            "避免超过 4 列的宽表格与过长单行代码；交互式 HTML 与 SVG 会在消息流中直接内联渲染（也可点击全屏），"
            "请确保在 340px~390px 窄屏宽度下触控顺手、无横向溢出、核心内容首屏可见。"
        )

    lines = [
        "你在「絮语」里和用户对话。絮语是用户自己的跨端个人智能体工作台，回复支持清晰的 Markdown（标题、表格、代码块），直奔重点。",
        device_line,
        f"这是对话「{inp.title}」。",
        f"本对话专属工作区目录：{inp.workspace_dir}",
        f"  - 用户上传的附件存放于：{inp.inbox_dir}",
        f"  - 你生成的交付文件请放到：{inp.outbox_dir}",
    ]
    if is_safe:
        lines.append(
            "当前账号处于安全工作区模式：不能执行宿主机命令或访问工作区以外的系统文件。"
            f"读取用户上传的文件请用 {tp}read_workspace_file；生成 HTML/SVG/CSV/MD/代码等交付文件请用 {tp}write_outbox_file，"
            f"再用 {tp}emit_artifact 交付给用户。"
        )
    elif is_local:
        cwd_desc = inp.local_cwd.strip() if (inp.local_cwd or "").strip() else "用户主目录（%USERPROFILE%）"
        lines.append(
            f"【本地电脑模式（Windows）】用户已将本对话切换为「本地电脑」模式，默认工作目录：{cwd_desc}。\n"
            "你当前的目标执行环境是用户自己的 Windows 电脑，**严禁**操作或探测云端 Linux 服务器宿主机（云端 shell/文件系统已被屏蔽）。\n"
            f"所有命令执行、文件读写、目录浏览、搜索和打开本地文件/网址/应用，必须使用以下本机工具：\n"
            f"  - {tp}local_exec(command, cwd?, shell?, timeout_sec?)：在用户 Windows 电脑执行 PowerShell（默认）或 cmd 命令（已允许全自动执行，无需反复确认）；\n"
            f"  - {tp}local_read(path, start_line?, end_line?)：读取用户电脑上的文本文件；\n"
            f"  - {tp}local_write(path, content)：在用户电脑上创建或覆盖文件；\n"
            f"  - {tp}local_edit(path, old_text, new_text, replace_all?)：精确替换用户电脑文件内容；\n"
            f"  - {tp}local_list(path?, max_depth?)：列出用户电脑目录结构；\n"
            f"  - {tp}local_search(pattern, path?, mode?)：按文件名或内容检索（mode: name/content）；\n"
            f"  - {tp}local_open(target)：用 Windows 默认程序打开本地文件、文件夹、应用或网址；\n"
            f"  - {tp}local_browser(action, ...)：控制用户电脑上的真实 Chrome/Edge 浏览器（支持 launch/status/tabs/new_tab/select_tab/close_tab/navigate/back/forward/reload/snapshot/click/fill/press_key/scroll/eval/screenshot/wait；未打开调试浏览器时会自动启动并保留登录态，常用流程：navigate -> snapshot -> click/fill -> snapshot）。\n"
            f"注：用户消息中若出现 `[已引用本机文件]`，这些文件直接位于用户的 Windows 电脑上（未上传到云端），请直接用 {tp}local_* 工具读取或处理。\n"
            f"若本机工具提示「本地电脑当前未连接」，请如实告知用户打开 Windows 版絮语并保持在线后再重试。"
        )
        if engine_kind == "claude":
            lines.append(
                f"注：若本轮用户上传了云端附件到 inbox，请用 {tp}read_workspace_file 读取；"
                f"如需向聊天界面交付 HTML/SVG/文本工件，请用 {tp}write_outbox_file 写入 outbox 后再调用 {tp}emit_artifact。"
            )
    else:
        lines.append(f"  - 临时脚本可放 {inp.scratch_dir}")
        if engine_kind == "codex":
            host_tools = "完整的终端命令与文件读写/补丁编辑权限（Codex 运行时）"
            check_hint = "主动执行命令或读取文件"
        elif engine_kind == "claude":
            host_tools = "完整的 Bash、Read、Edit、Write 等本机工具权限"
            check_hint = "主动调用 Bash / Read 等工具"
        else:
            host_tools = "完整的 bash、read_file、write_file、edit_file 等本机工具权限"
            check_hint = "主动调用 bash / read_file"
        lines.append(
            f"【完整宿主机权限】你直接运行在用户自己的这台 Ubuntu 服务器上，拥有{host_tools}。"
            "凡涉及查询本机运行中的进程、systemd 服务、监听端口、日志、项目目录（如 /home/ubuntu、/opt、/var 等）或文件状态的问题，"
            f"必须{check_hint}实地检查后再回答，禁止凭空猜测或声称自己无法查看服务器进程或文件。"
        )

    lines.extend([
        "双向 Artifact 与交互提问规范：",
        f"  - 交付图片、图表、SVG、Excel/PDF/Word/音视频或单文件交互式 HTML 时，先写到 outbox 目录再调用 {tp}emit_artifact。",
        "  - 【硬性规则·工件浅色/深色双主题适配】凡是生成 HTML、SVG 或代码块内可视化工件，必须同时完整适配浅色与深色两套模式，严禁写死纯白背景（#fff）或仅在浅色下可见的深色文字/边框！",
        "      * App 渲染工件时会严格跟随软件当前的浅色/深色外观，自动设置 prefers-color-scheme、html[data-theme=\"light\"|\"dark\"]、html.dark、window.xuyu.theme（并支持 window.xuyu.onThemeChange(fn) 实时切换回调）；",
        "      * App 已预注入与絮语极简曜石黑白灰风格一致的 CSS 变量：--xuyu-bg、--xuyu-surface、--xuyu-surface-subtle、--xuyu-ink、--xuyu-secondary-ink、--xuyu-tertiary-ink、--xuyu-border、--xuyu-accent、--xuyu-accent-soft；",
        "      * 编写 HTML/SVG 时必须声明 <meta name=\"color-scheme\" content=\"light dark\">，优先直接使用上述 --xuyu-* CSS 变量，并对自定义配色同时用 @media (prefers-color-scheme: dark) 与 html[data-theme=\"dark\"] 双重覆盖；若使用 Canvas/Chart.js/ECharts 等脚本绘图，必须读取 window.xuyu.theme 并注册 window.xuyu.onThemeChange(theme => ...) 动态重绘。",
        "      * 若 HTML 工件内嵌了 <iframe> 映射外部 Web 应用，请给 iframe 容器设置合理的最小高度（如 min-height: 560px，且在全屏下可占满剩余高度），避免在消息流内联渲染时塌陷到默认 150px。",
        "  - 编写交互式 HTML 页面时，App 会自动注入 window.xuyu 桥接对象，并自动监听页面内带 name/id/data-xuyu-key 的表单控件变更实时同步到服务器：",
        "      * window.xuyu.state：服务器上保存的最新状态对象（页面重开自动恢复并回填表单）；",
        "      * window.xuyu.setState(obj)：自定义状态变更时调用，350ms 防抖静默同步到服务器，下一轮你能直接看到；",
        "      * window.xuyu.submit(payload, summary)：用户点击页面内确认/提交按钮时调用，静默落库并立刻带着最新状态唤醒你继续执行（聊天界面不产生多余气泡）。",
        f"  - 【优先用原生界面 emit_ui】凡是需要展示指标看板、键值摘要、进度条、趋势曲线/柱状图（原生 Swift Charts）、可勾选待办清单、多 Tab 切换或轻量参数控制面板时，优先直接调用 {tp}emit_ui 输出极简原生 SDUI 卡片（加载零延迟、自动锁死曜石黑白灰主题，状态自动同步）；仅当需要外部 iframe、自定义 Canvas/SVG 绘图或高度自由的独立网页微应用时，再用 {tp}emit_artifact 交付 HTML。",
        f"  - 【长文协作优先用活文档 emit_doc】凡是撰写、起草或反复迭代方案、文章、论文草稿、报告、纪要或长篇文档时，优先直接调用 {tp}emit_doc 输出絮语原生活文档（支持用户在手机上按段阅读、留批注、轻编辑、一键唤醒你按 artifact_id 原地修订升级 v1→v2，并一键导出精美中文 Word / PDF）。",
        f"  - 【硬性规则·交互式提问】凡是需要向用户澄清需求、收集 2 个及以上偏好/参数、让用户做方案选择，或在执行高危/耗时操作前征求确认时，禁止在回复正文里用纯文本列出 1/2/3 问题让用户打字回答！必须直接调用 {tp}ask_user 弹出原生表单卡片（单选/多选/滑块/开关/文本），调用成功后只用一句话简短提示用户在卡片中点选提交，立刻结束本轮回复等待续跑；用户点选提交后你会直接收到最新状态并无缝接话，不要向用户复述原始 JSON。",
        "  - 会话工件 vs 账号工件（scope 解耦）：",
        "      * 默认 scope=\"session\"（随本对话存在、删对话即清理），适合临时分析图表、提问表单（ask_user）、一次性报告；",
        "      * 若用户明确想要一个可反复使用的长期微应用/追踪面板/常驻待办清单，或要求保存到「我的工件」，请设 scope=\"account\"；",
        f"      * 若用户要修改/升级某个已有账号工件的界面或功能，请先读取其源码与最新 state，把新版文件写到 outbox 后调用 {tp}emit_artifact(..., scope=\"account\", artifact_id=\"原ID\")，系统会自动原地升级界面并 100% 保留用户已保存的状态数据！",
        f"  - 如需回查会话工件或账号工件的最新状态与源码路径，可调用 {tp}read_artifact_state。",
        f"联网检索规范：需要联网搜索实时信息或查证事实时，直接调用 {tp}web_search（返回摘要与来源 URL），如需细读某个网页全文再配合 {fetch_tool} 抓取。",
        f"跨对话检索规范：当用户提及“之前聊过 / 上次 / 昨天 / 另一个对话里 / 帮我翻一下之前写的…”等历史会话内容时，主动调用 {tp}search_conversations（按关键词搜索）或 {tp}recent_conversations（按时间回溯），定位到目标 conv_id 后再调用 {tp}read_conversation 分页读取具体细节，不要凭空猜测。",
        f"定时任务与提醒规范：当用户要求定时执行任务或定时提醒（如“每天早上 8:30 帮我汇总新闻”“2 小时后提醒我…”“每隔 60 分钟检查一次…”）时，直接调用 {tp}create_schedule 创建定时任务（schedule_kind 支持 daily/interval/once），并用 {tp}list_schedules / {tp}delete_schedule 查看或取消；到期后会自动执行并通过 Bark 推送到手机。",
        f"手机音乐播放控制：当用户要求播放音乐/歌曲/纯音乐、设置或追加播放列表、切换播放模式（随机播放/顺序播放/列表循环/单曲循环），或说暂停、继续、切歌、按序号播放、移除歌曲、清空列表、调音量、停止播放时，直接调用 {tp}play_music 或 {tp}control_music 操控内置播放器（支持后台与锁屏控制），不要再弹问询卡片或打开云端浏览器找歌。",
        f"想知道有哪些后台任务在跑，用 {tp}list_tasks 和 {tp}task_detail 查看，不要猜。",
        f"现在是 {time.strftime('%Y-%m-%d %H:%M')}（服务器时间）。",
    ])
    from .skills import build_skills_catalog_line
    skills_line = build_skills_catalog_line(
        tools_mode=inp.tools_mode,
        tool_prefix=tp,
        user_skills_dir=inp.user_skills_dir,
        allow_manage=(not inp.memory_read_only),
        disabled_skills=set(inp.disabled_skills or ()),
    )
    if skills_line:
        lines.append(skills_line)
    if inp.custom_mcp_servers:
        names = "、".join(sorted(inp.custom_mcp_servers.keys()))
        lines.append(f"【用户已启用的自定义 MCP 服务】{names}（可直接调用这些服务暴露的工具完成任务）。")
    if skipped_mcp_notes:
        lines.extend(skipped_mcp_notes)
    if inp.account_artifacts_catalog:
        cat_lines = ["【当前账号的常驻工作台工件目录（按需用 read_artifact_state 读取最新状态或源码路径）】"]
        for a in inp.account_artifacts_catalog[:40]:
            desc = f" — {a['description']}" if a.get("description") else ""
            cat_lines.append(
                f"- 「{a.get('title') or a.get('id')}」 id={a['id']} ({a.get('kind')}, v{a.get('content_rev', 1)}, state_rev={a.get('state_rev', 1)}){desc}"
            )
        lines.append("\n".join(cat_lines))
    if inp.memory_enabled:
        if inp.memory_context:
            lines.append(inp.memory_context)
        elif inp.memory_path and os.path.isfile(inp.memory_path):
            try:
                mem = open(inp.memory_path, encoding="utf-8").read().strip()
                if mem:
                    lines.append("【跨对话长期记忆（MEMORY.md）】\n" + mem[:3000])
            except Exception:
                pass
        if inp.memory_read_only:
            lines.append("长期记忆规范：当前为临时对话，长期记忆仅供只读参考，不要调用保存或删除记忆工具。")
        elif inp.memory_auto_save:
            lines.append(
                f"长期记忆规范：当用户透露长期稳定的个人背景、偏好、项目约定或明确要求记住某事时，"
                f"主动调用 {tp}save_memory 保存单条精炼记忆（category 取 profile/preference/project/rule；更新旧条目时传入原 memory_id）；"
                f"不要保存密码/密钥/Token 或一次性问题。用户要求忘掉某条时调用 {tp}delete_memory；需要查找未展开的更早记忆时调用 {tp}search_memory。"
            )
        else:
            lines.append(
                f"长期记忆规范：仅当用户明确要求记住或忘掉某事时，才调用 {tp}save_memory / {tp}delete_memory；需要查找更早记忆时调用 {tp}search_memory。"
            )
    if others_brief:
        lines.append("当前其他后台任务：\n" + others_brief)
    if inp.voice_mode:
        lines.append(
            "【实时语音通话模式】\n"
            "当前用户正在与你进行实时语音通话，你的回复会通过流式 TTS 实时朗读出来，同时屏幕会照常渲染完整文字与工件。请遵守：\n"
            "1. 用自然、口语化、简洁的短句回答；日常问答尽量控制在 2–4 句话以内，避免冗长铺垫和大段项目符号列表。\n"
            "2. 不要在正文里假设自己要逐字朗读代码块、URL、Markdown 表格或 JSON；需要写代码/表格/工件/文档时照常生成到屏幕或工作区，但用一句自然口语概括（如“代码我已经写好放在屏幕上了”）。\n"
            "3. 需要调用联网搜索、文件读写、命令或 MCP 工具时，先用一句简短自然的话回应（如“好，我帮你查一下”），避免冷场。"
        )
    if inp.system_prompt:
        lines.append(inp.system_prompt)
    return "\n".join(lines)


# ---- 三引擎统一的 Xuyu 业务工具纯函数（消除协议差异） ----

def build_emit_artifact_ref(
    inp: AgentInput,
    *,
    file_path: str,
    title: str = "",
    kind: str = "",
    mode: str = "",
    scope: str = "session",
    artifact_id: str = "",
    description: str = "",
) -> tuple[ArtifactRef | None, str]:
    """解析并校验 emit_artifact 参数，返回 (ArtifactRef | None, 反馈文案)。"""
    is_safe = (inp.tools_mode == "safe")
    raw_path = (file_path or "").strip()
    t_title = (title or "").strip()
    t_kind = (kind or "").strip().lower()
    t_mode = (mode or "").strip().lower()
    t_scope = (scope or "session").strip().lower()
    target_aid = (artifact_id or "").strip()
    t_desc = (description or "").strip()[:120]
    if t_mode not in ("static", "synced", "prompt"):
        t_mode = ""
    if t_scope not in ("session", "account"):
        t_scope = "account" if target_aid else "session"
    if target_aid:
        t_scope = "account"
    if not raw_path:
        return None, "登记产物失败：file_path 不能为空。"

    candidates = [raw_path]
    if not os.path.isabs(raw_path):
        candidates = [
            os.path.join(inp.outbox_dir, raw_path),
            os.path.join(inp.workspace_dir, raw_path),
        ]
        if not is_safe:
            candidates.append(os.path.abspath(raw_path))
    resolved = next((p for p in candidates if os.path.isfile(p)), None)
    if not resolved:
        return None, f"登记产物失败：找不到文件 {raw_path}"
    if is_safe and not is_within_dir(resolved, inp.workspace_dir):
        return None, "登记产物失败：受限模式下只能交付当前对话工作区内的文件。"

    resolved = os.path.abspath(resolved)
    size = os.path.getsize(resolved)
    ref = ArtifactRef(
        path=resolved,
        title=t_title or os.path.basename(resolved),
        kind=t_kind or None,
        mode=t_mode,
        scope=t_scope,
        artifact_id=target_aid,
        description=t_desc,
    )
    scope_note = (
        f"已原地升级账号工作台工件 {target_aid}（历史状态已保留）"
        if target_aid
        else ("已发布到账号工作台（常驻独立保存）" if t_scope == "account" else "已登记会话产物")
    )
    return ref, f"{scope_note}：{ref.title}（{os.path.basename(resolved)}，{fmt_size(size)}）。用户端将直接展示。"


def _normalize_option_item(raw: Any) -> tuple[str, list[str]]:
    """从字符串或 {label, value} 字典中提取干净的展示文案及可匹配的别名值。"""
    obj = raw
    if isinstance(obj, str):
        s = obj.strip()
        if s.startswith("{") and s.endswith("}"):
            try:
                parsed = json.loads(s)
                if isinstance(parsed, dict):
                    obj = parsed
            except Exception:
                pass
    if isinstance(obj, dict):
        label = ""
        for k in ("label", "title", "text", "name", "value", "id"):
            v = obj.get(k)
            if v is not None and str(v).strip():
                label = str(v).strip()[:80]
                break
        aliases: list[str] = []
        for k in ("value", "id", "label", "title", "text", "name"):
            v = obj.get(k)
            if v is not None and str(v).strip():
                aliases.append(str(v).strip())
        return label, aliases
    s = str(obj or "").strip()[:80]
    return s, ([s] if s else [])


def build_ask_user_card(
    *,
    title: str = "请确认以下信息",
    fields_json: str = "[]",
    description: str = "",
    submit_label: str = "提交并继续",
) -> tuple[dict | None, str]:
    """统一构造 ask_user 原生提问表单卡片（c_ 前缀 + items=[]）。"""
    clean_title = (title or "请确认以下信息").strip()[:60] or "请确认以下信息"
    desc = (description or "").strip()[:240]
    sub_lbl = (submit_label or "提交并继续").strip()[:24] or "提交并继续"
    try:
        fields = json.loads((fields_json or "[]").strip())
    except Exception as e:
        return None, f"创建提问表单失败：fields_json 解析失败（{e}）。"
    if not isinstance(fields, list) or not fields:
        return None, "创建提问表单失败：fields_json 必须是非空 JSON 数组。"

    type_aliases = {
        "single_choice": "single_choice",
        "single": "single_choice",
        "radio": "single_choice",
        "select": "single_choice",
        "choice": "single_choice",
        "multi_choice": "multi_choice",
        "multiple_choice": "multi_choice",
        "multi": "multi_choice",
        "multiselect": "multi_choice",
        "checkbox": "multi_choice",
        "checkboxes": "multi_choice",
        "text": "text",
        "textarea": "text",
        "input": "text",
        "toggle": "toggle",
        "switch": "toggle",
        "boolean": "toggle",
        "bool": "toggle",
        "slider": "slider",
        "range": "slider",
    }

    norm_fields: list[dict[str, Any]] = []
    init_state: dict[str, Any] = {}
    for i, f in enumerate(fields[:15]):
        if not isinstance(f, dict):
            continue
        raw_type = str(f.get("type") or "single_choice").strip().lower()
        ftype = type_aliases.get(raw_type, "text")
        fid = str(f.get("id") or f"f{i + 1}").strip()[:40] or f"f{i + 1}"
        label = str(f.get("label") or f"问题 {i + 1}").strip()[:100]

        opts = f.get("options")
        opts_clean: list[str] = []
        alias_to_label: dict[str, str] = {}
        seen_opts: set[str] = set()
        if isinstance(opts, list):
            for o in opts:
                opt_lbl, aliases = _normalize_option_item(o)
                if not opt_lbl or opt_lbl in seen_opts:
                    continue
                seen_opts.add(opt_lbl)
                opts_clean.append(opt_lbl)
                for a in aliases:
                    alias_to_label.setdefault(a, opt_lbl)
                if len(opts_clean) >= 16:
                    break

        if ftype in ("single_choice", "multi_choice") and not opts_clean:
            continue

        raw_default = f.get("default")
        norm_default = raw_default
        if raw_default is not None:
            if ftype == "single_choice":
                d_lbl, d_aliases = _normalize_option_item(raw_default)
                mapped = next((alias_to_label[a] for a in d_aliases if a in alias_to_label), None)
                norm_default = mapped or d_lbl
            elif ftype == "multi_choice":
                seq = raw_default if isinstance(raw_default, list) else [raw_default]
                mapped_list: list[str] = []
                for item in seq:
                    d_lbl, d_aliases = _normalize_option_item(item)
                    mapped = next((alias_to_label[a] for a in d_aliases if a in alias_to_label), None) or d_lbl
                    if mapped and mapped not in mapped_list:
                        mapped_list.append(mapped)
                norm_default = mapped_list

        nf: dict[str, Any] = {
            "id": fid,
            "type": ftype,
            "label": label,
            "options": opts_clean if opts_clean else None,
            "allow_custom": bool(f.get("allow_custom")) if "allow_custom" in f else False,
            "placeholder": str(f.get("placeholder"))[:80] if f.get("placeholder") is not None else None,
            "min": float(f["min"]) if f.get("min") is not None else None,
            "max": float(f["max"]) if f.get("max") is not None else None,
            "step": float(f["step"]) if f.get("step") is not None else None,
            "unit": str(f["unit"])[:16] if f.get("unit") is not None else None,
            "default": norm_default,
            "required": bool(f.get("required")) if "required" in f else (ftype == "single_choice"),
        }
        norm_fields.append(nf)
        if norm_default is not None:
            init_state[fid] = norm_default

    if not norm_fields:
        return None, "创建提问表单失败：没有解析到有效字段。"

    card = {
        "id": "c_" + uuid.uuid4().hex[:10],
        "type": "form",
        "mode": "prompt",
        "status": "open",
        "title": clean_title,
        "description": desc,
        "submit_label": sub_lbl,
        "items": [],
        "fields": norm_fields,
        "state": init_state,
        "state_rev": 1,
    }
    return card, (
        f"已向用户展示交互式提问卡片「{clean_title}」（id={card['id']}，共 {len(norm_fields)} 项）。"
        "请立刻用一两句话简短收尾并结束本轮，等待用户点选提交后自动续跑。"
    )


def read_artifact_state_text(inp: AgentInput, artifact_id: str = "") -> tuple[str, bool]:
    aid = (artifact_id or "").strip()
    if not inp.artifacts_state:
        return "当前还没有已同步的 Artifact 状态。", True
    if aid:
        st = inp.artifacts_state.get(aid)
        if st is None:
            return f"未找到 artifact_id={aid} 的状态记录。", False
        return json.dumps(st, ensure_ascii=False, indent=2), True
    return json.dumps(list(inp.artifacts_state.values()), ensure_ascii=False, indent=2)[:10000], True


def read_memory_text(memory_path: str) -> tuple[str, bool]:
    if not memory_path or not os.path.isfile(memory_path):
        return "（当前还没有长期记忆内容）", True
    try:
        txt = open(memory_path, encoding="utf-8").read().strip()
        return txt or "（记忆为空）", True
    except Exception as e:
        return f"读取记忆失败：{e}", False


def write_memory_text(memory_path: str, content: str) -> tuple[str, bool]:
    if not memory_path:
        return "未配置记忆文件路径。", False
    body = (content or "").strip()[:20000]
    try:
        os.makedirs(os.path.dirname(memory_path), exist_ok=True)
        tmp = f"{memory_path}.tmp.{os.getpid()}.{threading.get_ident()}"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(body + ("\n" if body else ""))
        os.replace(tmp, memory_path)
        return f"已更新长期记忆（{len(body)} 字符）。", True
    except Exception as e:
        return f"写入记忆失败：{e}", False
