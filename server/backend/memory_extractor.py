"""后台轻量快模型 HTTP 调用器：长期记忆静默提取 & 对话自动生成标题（零子进程、零聊天延迟）。"""
from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from typing import Any

from engines._common import SEARCH_FALLBACK_MODEL, SEARCH_MODEL, upstream_models

from .config import log, strip_hidden
from .pricing import estimate_cost_usd
from .memory_store import MEMORY_CATEGORY_LABELS

_EXTRACT_SYSTEM = """你是「絮语」的后台长期记忆提炼器。
你的唯一任务是阅读「已有记忆」和「最近对话」，判断用户是否明确透露了值得跨对话长期保留的稳定信息。

只保留以下 4 类（category）：
- profile：长期个人背景（阶段、职业、城市、常用技术栈、兴趣等）
- preference：回答风格、语言、格式、沟通习惯等偏好
- project：长期维护的项目名称、域名、服务器约定、架构习惯等
- rule：用户要求 AI 以后始终遵守或避免的规则

严格忽略：
- 一次性提问、临时报错排查、当天日程/闲聊、AI 自己给出的建议
- 任何密码、API Key、Token、私钥、手机号、身份证号等敏感凭据
- 已有记忆中已经涵盖、没有新信息的重复内容

要求：
- 每条 content 必须是简洁客观的第三人称/陈述句（不超过 120 字）
- 如果新信息是修正/补充某条已有记忆，使用 op="update" 并带上原 memory_id
- 如果用户明确说“忘掉某条”或旧记忆明显作废，使用 op="delete" 并带上原 memory_id
- 最多输出 3 条动作；如果没有值得长期记住的新内容，严格返回 {"actions": []}

只输出合法 JSON，不要任何解释、Markdown 代码块或多余文字：
{"actions":[{"op":"add","category":"preference","content":"...","memory_id":""}]}"""

_TITLE_SYSTEM = """你是一个对话标题生成器。根据用户的首条消息（以及可选的附件名或回复摘要），生成一个简洁自然的对话标题。
要求：
- 与用户语言一致（中文通常 4～14 个字，英文 3～6 个词）
- 精准概括主题，不要泛泛的“新对话”“问题咨询”
- 只输出标题本身，不要加引号、不要加“标题：”前缀、不要句尾标点、不要换行。"""

_inflight_lock = threading.Lock()
_inflight_keys: set[tuple[str, str]] = set()
_last_run_at: dict[tuple[str, str], float] = {}
_title_inflight_lock = threading.Lock()
_title_inflight_keys: set[tuple[str, str]] = set()

_COOLDOWN_SEC = 15.0
_MIN_USER_CHARS = 6
_MAX_ACTIONS = 3
_MAX_CTX_CHARS = 4000
_DEFAULT_FAST_MODEL = "gpt-6-luna"


def _pick_extract_targets() -> list[tuple[str, str]]:
    """构造轻量快模型优先的回退调用列表：[(protocol, model_id), ...]。"""
    override = (os.getenv("XUYU_MEMORY_EXTRACT_MODEL") or "").strip()
    haiku_env = (os.getenv("ANTHROPIC_DEFAULT_HAIKU_MODEL") or "").strip()
    targets: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()

    def _add(proto: str, model: str):
        m = (model or "").strip()
        if not m:
            return
        key = (proto, m)
        if key not in seen:
            seen.add(key)
            targets.append(key)

    if override:
        low = override.lower()
        if "gemini" in low:
            _add("gemini", override)
        elif "claude" in low:
            _add("anthropic", override)
        else:
            _add("responses", override)

    # 1) 默认首选 Modelflare 性价比最高的 gpt-6-luna（openai-stable: $0.02/M in, $0.10/M out）
    _add("responses", _DEFAULT_FAST_MODEL)

    try:
        models = upstream_models() or []
    except Exception:
        models = []

    # 2) Gemini flash-lite / flash 自动兜底
    for m in models:
        ml = m.lower()
        if "gemini" in ml and "flash-lite" in ml:
            _add("gemini", m)
            break
    for m in models:
        ml = m.lower()
        if "gemini" in ml and "flash" in ml:
            _add("gemini", m)
            break
    _add("gemini", SEARCH_FALLBACK_MODEL)

    # 2) Claude haiku
    if haiku_env:
        _add("anthropic", haiku_env)
    for m in models:
        ml = m.lower()
        if "claude" in ml and "haiku" in ml:
            _add("anthropic", m)
            break

    # 3) OpenAI Responses fallback
    _add("responses", SEARCH_MODEL)
    return targets


def _call_gemini(
    base: str,
    token: str,
    model: str,
    system_prompt: str,
    user_prompt: str,
    *,
    json_mode: bool = False,
    max_tokens: int = 600,
) -> str:
    gen_cfg: dict[str, Any] = {
        "temperature": 0.1 if json_mode else 0.3,
        "maxOutputTokens": max_tokens,
    }
    if json_mode:
        gen_cfg["responseMimeType"] = "application/json"
    payload = {
        "systemInstruction": {"parts": [{"text": system_prompt}]},
        "contents": [{"role": "user", "parts": [{"text": user_prompt}]}],
        "generationConfig": gen_cfg,
    }
    req = urllib.request.Request(
        f"{base}/v1beta/models/{model}:generateContent",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "x-goog-api-key": token,
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=25) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))
    texts: list[str] = []
    for cand in data.get("candidates") or []:
        parts = (cand.get("content") or {}).get("parts") or []
        for p in parts:
            if isinstance(p, dict) and p.get("text"):
                texts.append(str(p["text"]))
    um = data.get("usageMetadata") if isinstance(data.get("usageMetadata"), dict) else {}
    usage = {
        "input_tokens": int(um.get("promptTokenCount") or 0),
        "cached_input_tokens": int(um.get("cachedContentTokenCount") or 0),
        "output_tokens": int(um.get("candidatesTokenCount") or 0),
        "cached_included_in_input": True,
    }
    return "\n".join(texts).strip(), usage


def _call_anthropic(
    base: str,
    token: str,
    model: str,
    system_prompt: str,
    user_prompt: str,
    *,
    max_tokens: int = 600,
) -> tuple[str, dict[str, Any]]:
    payload = {
        "model": model,
        "max_tokens": max_tokens,
        "temperature": 0.2,
        "system": system_prompt,
        "messages": [{"role": "user", "content": user_prompt}],
    }
    req = urllib.request.Request(
        f"{base}/v1/messages",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "x-api-key": token,
            "Authorization": f"Bearer {token}",
            "anthropic-version": "2023-06-01",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=25) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))
    texts: list[str] = []
    for block in data.get("content") or []:
        if isinstance(block, dict) and block.get("type") == "text" and block.get("text"):
            texts.append(str(block["text"]))
    u = data.get("usage") if isinstance(data.get("usage"), dict) else {}
    usage = {
        "input_tokens": int(u.get("input_tokens") or 0),
        "cached_input_tokens": int(u.get("cache_read_input_tokens") or 0),
        "cache_write_tokens": int(u.get("cache_creation_input_tokens") or 0),
        "output_tokens": int(u.get("output_tokens") or 0),
        "cached_included_in_input": False,
    }
    return "\n".join(texts).strip(), usage


def _call_responses(
    base: str,
    token: str,
    model: str,
    system_prompt: str,
    user_prompt: str,
) -> tuple[str, dict[str, Any]]:
    payload = {
        "model": model,
        "instructions": system_prompt,
        "input": user_prompt,
    }
    req = urllib.request.Request(
        f"{base}/v1/responses",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))
    texts: list[str] = []
    for item in data.get("output") or []:
        if not isinstance(item, dict) or item.get("type") != "message":
            continue
        for part in item.get("content") or []:
            if isinstance(part, dict) and part.get("text"):
                texts.append(str(part["text"]))
    if not texts and isinstance(data.get("output_text"), str):
        texts.append(data["output_text"])
    u = data.get("usage") if isinstance(data.get("usage"), dict) else {}
    in_det = u.get("input_tokens_details") if isinstance(u.get("input_tokens_details"), dict) else {}
    usage = {
        "input_tokens": int(u.get("input_tokens") or 0),
        "cached_input_tokens": int(in_det.get("cached_tokens") or 0),
        "output_tokens": int(u.get("output_tokens") or 0),
        "cached_included_in_input": True,
    }
    return "\n".join(texts).strip(), usage


_last_llm_usage = threading.local()


def call_fast_llm_with_usage(
    system_prompt: str,
    user_prompt: str,
    *,
    json_mode: bool = False,
    max_tokens: int = 600,
) -> tuple[str, str, str, dict[str, Any]]:
    """依次尝试快模型调用上游 HTTP API，返回 (text, used_model, error, usage)。"""
    _last_llm_usage.data = {}
    out, used_model, err = call_fast_llm(
        system_prompt, user_prompt, json_mode=json_mode, max_tokens=max_tokens
    )
    usage = dict(getattr(_last_llm_usage, "data", {}) or {})
    return out, used_model, err, usage


def call_fast_llm(
    system_prompt: str,
    user_prompt: str,
    *,
    json_mode: bool = False,
    max_tokens: int = 600,
) -> tuple[str, str, str]:
    """依次尝试快模型调用上游 HTTP API，返回 (text, used_model, error) 并记录线程局部用量。"""
    _last_llm_usage.data = {}
    anthropic_base = (os.getenv("ANTHROPIC_BASE_URL") or os.getenv("OPENAI_BASE_URL") or "https://modelflare.dev").rstrip("/")
    if anthropic_base.endswith("/v1"):
        anthropic_base = anthropic_base[:-3].rstrip("/")
    openai_base = (os.getenv("OPENAI_BASE_URL") or anthropic_base or "https://modelflare.dev").rstrip("/")
    if openai_base.endswith("/v1"):
        openai_base = openai_base[:-3].rstrip("/")
    token = os.getenv("OPENAI_API_KEY") or os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    if not token:
        return "", "", "no_token"

    last_err = ""
    for proto, model in _pick_extract_targets():
        try:
            if proto == "gemini":
                out, usage = _call_gemini(
                    anthropic_base, token, model, system_prompt, user_prompt,
                    json_mode=json_mode, max_tokens=max_tokens,
                )
            elif proto == "anthropic":
                out, usage = _call_anthropic(
                    anthropic_base, token, model, system_prompt, user_prompt,
                    max_tokens=max_tokens,
                )
            else:
                out, usage = _call_responses(openai_base, token, model, system_prompt, user_prompt)
            if out:
                _last_llm_usage.data = usage
                return out, f"{proto}/{model}", ""
        except urllib.error.HTTPError as e:
            try:
                detail = e.read().decode("utf-8", "ignore")[:180]
            except Exception:
                detail = ""
            last_err = f"{proto}/{model} HTTP {e.code} {detail}"
        except Exception as e:
            last_err = f"{proto}/{model} {type(e).__name__}: {e}"
    return "", "", last_err


def _record_aux_usage(store, *, source: str, used_model: str, usage: dict[str, Any], conv_id: str = "", run_id: str = "") -> None:
    if not usage or not hasattr(store, "record_api_usage"):
        return
    try:
        in_tok = int(usage.get("input_tokens") or 0)
        cached_tok = int(usage.get("cached_input_tokens") or 0)
        cw_tok = int(usage.get("cache_write_tokens") or 0)
        out_tok = int(usage.get("output_tokens") or 0)
        cached_incl = bool(usage.get("cached_included_in_input", True))
        group_override = store.get_modelflare_group() if hasattr(store, "get_modelflare_group") else None
        cost = estimate_cost_usd(
            used_model,
            input_tokens=in_tok,
            cached_input_tokens=cached_tok,
            cache_write_tokens=cw_tok,
            output_tokens=out_tok,
            cached_included_in_input=cached_incl,
            context_tokens=in_tok if cached_incl else (in_tok + cached_tok + cw_tok),
            group_override=group_override,
        )
        total_in = in_tok if cached_incl else (in_tok + cached_tok + cw_tok)
        store.record_api_usage(
            source=source,
            model=used_model,
            input_tokens=total_in,
            cached_input_tokens=cached_tok,
            output_tokens=out_tok,
            cost_usd=cost,
            estimated=True,
            conv_id=conv_id,
            run_id=run_id,
        )
    except Exception:
        pass


# ---- 1) 后台静默长期记忆自动提取 ----

def _parse_actions(raw_text: str) -> list[dict[str, Any]]:
    text = (raw_text or "").strip()
    if not text:
        return []
    text = re.sub(r"^```(?:json)?\s*", "", text, flags=re.I)
    text = re.sub(r"\s*```$", "", text)
    parsed: Any = None
    try:
        parsed = json.loads(text)
    except Exception:
        m = re.search(r"\{[\s\S]*\}", text)
        if not m:
            return []
        try:
            parsed = json.loads(m.group(0))
        except Exception:
            return []
    if isinstance(parsed, dict):
        acts = parsed.get("actions")
        return acts if isinstance(acts, list) else []
    if isinstance(parsed, list):
        return parsed
    return []


def _build_recent_conv_block(store, conv_id: str) -> tuple[str, bool]:
    rows = store.q(
        """SELECT role, content FROM messages
           WHERE conv_id=? AND role IN ('user', 'assistant') AND COALESCE(TRIM(content), '') != ''
           ORDER BY ord DESC LIMIT 6""",
        (conv_id,),
    )
    if not rows:
        return "", False
    rows.reverse()

    latest_user = next((str(r["content"] or "") for r in reversed(rows) if r["role"] == "user"), "")
    compact_user = re.sub(r"\s+", "", strip_hidden(latest_user))
    if len(compact_user) < _MIN_USER_CHARS:
        return "", False

    conv_lines: list[str] = []
    used = 0
    for r in rows:
        role_label = "用户" if r["role"] == "user" else "助手"
        txt = strip_hidden(str(r["content"] or "")).strip()
        if len(txt) > 900:
            txt = txt[:900] + "…"
        line = f"{role_label}：{txt}"
        if used + len(line) > _MAX_CTX_CHARS:
            break
        conv_lines.append(line)
        used += len(line)
    if not conv_lines:
        return "", False
    return "\n\n".join(conv_lines), True


def _build_extract_prompt(store, conv_id: str) -> tuple[str, bool]:
    conv_block, should_run = _build_recent_conv_block(store, conv_id)
    if not should_run:
        return "", False

    existing = store.list_memories(limit=60)
    if existing:
        mem_lines = [
            f"- [{m['id']}] [{MEMORY_CATEGORY_LABELS.get(m['category'], '背景')}] {m['content']}"
            for m in existing
        ]
        mem_block = "\n".join(mem_lines)
    else:
        mem_block = "（当前为空）"

    prompt = f"【已有长期记忆】\n{mem_block}\n\n【最近对话】\n" + conv_block
    return prompt, True


_PROJECT_EXTRACT_SYSTEM = (
    "你是严谨的「项目记忆」提炼助手。请根据最近对话和【已有项目记忆】，仅提炼与**当前项目本身**相关的长期事实：\n"
    "- 技术选型、架构决策、接口/规范约定、重要结论、阶段进展、项目约束与待办共识；\n"
    "- 严禁记录账号通用个人信息、闲聊、临时情绪、密钥/Token/密码；\n"
    "- 如果某条已有项目记忆被更新或推翻，请用 update 或 delete 并填入对应 memory_id；\n"
    "- 没有值得沉淀的新增项目事实时，返回 {\"actions\": []}。\n"
    "严格只输出 JSON：{\"actions\": [{\"op\": \"add|update|delete\", \"memory_id\": \"\", \"content\": \"精炼中文事实（<=120字）\"}]}"
)


def extract_and_apply_project(store, project_id: str, conv_id: str, run_id: str = "") -> dict[str, Any]:
    """为指定项目执行一次项目级记忆自动提炼（仅沉淀本项目结论、决策与约定）。"""
    pid = (project_id or "").strip()
    if not pid or not hasattr(store, "list_project_memories"):
        return {"ok": True, "skipped": "no_project", "added": 0, "updated": 0, "deleted": 0}
    proj = store.q1("SELECT id, name, COALESCE(memory_enabled, 1) AS memory_enabled FROM projects WHERE id=?", (pid,))
    if not proj:
        return {"ok": True, "skipped": "project_missing", "added": 0, "updated": 0, "deleted": 0}
    if not bool(proj.get("memory_enabled")):
        return {"ok": True, "skipped": "project_memory_disabled", "added": 0, "updated": 0, "deleted": 0}

    conv_block, should_run = _build_recent_conv_block(store, conv_id)
    if not should_run:
        return {"ok": True, "skipped": "trivial", "added": 0, "updated": 0, "deleted": 0}

    existing = store.list_project_memories(pid, limit=60)
    mem_block = "\n".join(f"- [{m['id']}] {m['content']}" for m in existing) if existing else "（当前为空）"
    user_prompt = f"【所属项目】{proj.get('name') or ''}\n\n【已有项目记忆】\n{mem_block}\n\n【最近对话】\n{conv_block}"

    raw_out, used_model, err, usage = call_fast_llm_with_usage(
        _PROJECT_EXTRACT_SYSTEM, user_prompt, json_mode=True, max_tokens=600
    )
    if err == "no_token":
        return {"ok": False, "skipped": "no_token", "added": 0, "updated": 0, "deleted": 0}
    if not used_model:
        log(f"[project-memory-extract] user={store.user_id} project={pid} conv={conv_id} failed: {err}")
        return {"ok": False, "error": err, "added": 0, "updated": 0, "deleted": 0}
    _record_aux_usage(store, source="memory", used_model=used_model, usage=usage, conv_id=conv_id, run_id=run_id)

    actions = _parse_actions(raw_out)[:_MAX_ACTIONS]
    added = updated = deleted = 0
    for act in actions:
        if not isinstance(act, dict):
            continue
        op = str(act.get("op") or "").strip().lower()
        content = str(act.get("content") or "").strip()
        mem_id = str(act.get("memory_id") or "").strip()
        if op == "delete" and mem_id:
            code, _ = store.delete_project_memory(pid, mem_id)
            if code == 200:
                deleted += 1
        elif op in ("add", "update") and content:
            target_id = mem_id if op == "update" else ""
            code, resp = store.create_or_update_project_memory(
                pid,
                content=content,
                memory_id=target_id,
                source="ai",
                source_conv_id=conv_id,
            )
            if code < 400:
                if resp.get("updated"):
                    updated += 1
                elif not resp.get("deduped"):
                    added += 1

    if added or updated or deleted:
        log(
            f"[project-memory-extract] user={store.user_id} project={pid} conv={conv_id} "
            f"model={used_model} add={added} update={updated} delete={deleted}"
        )
    return {"ok": True, "model": used_model, "added": added, "updated": updated, "deleted": deleted}


def extract_and_apply(store, conv_id: str, run_id: str = "", force: bool = False) -> dict[str, Any]:
    """执行一次账号记忆提炼；若对话归属某项目，则同步执行项目专属记忆提炼。"""
    settings = store.get_memory_settings()
    if not settings["enabled"]:
        return {"ok": True, "skipped": "disabled", "added": 0, "updated": 0, "deleted": 0}

    conv_row = store.q1("SELECT COALESCE(project_id, '') AS project_id FROM conversations WHERE id=?", (conv_id,))
    project_id = str((conv_row or {}).get("project_id") or "").strip()

    if not force and not settings["auto_save"]:
        res: dict[str, Any] = {"ok": True, "skipped": "auto_save_off", "added": 0, "updated": 0, "deleted": 0}
        if project_id:
            res["project_memory"] = extract_and_apply_project(store, project_id, conv_id, run_id=run_id)
        return res

    user_prompt, should_run = _build_extract_prompt(store, conv_id)
    if not should_run:
        return {"ok": True, "skipped": "trivial", "added": 0, "updated": 0, "deleted": 0}

    raw_out, used_model, err, usage = call_fast_llm_with_usage(
        _EXTRACT_SYSTEM, user_prompt, json_mode=True, max_tokens=600
    )
    if err == "no_token":
        return {"ok": False, "skipped": "no_token", "added": 0, "updated": 0, "deleted": 0}
    if not used_model:
        log(f"[memory-extract] user={store.user_id} conv={conv_id} failed: {err}")
        return {"ok": False, "error": err, "added": 0, "updated": 0, "deleted": 0}
    _record_aux_usage(store, source="memory", used_model=used_model, usage=usage, conv_id=conv_id, run_id=run_id)

    actions = _parse_actions(raw_out)[:_MAX_ACTIONS]
    added = 0
    updated = 0
    deleted = 0
    details: list[dict[str, Any]] = []

    for act in actions:
        if not isinstance(act, dict):
            continue
        op = str(act.get("op") or "").strip().lower()
        cat = str(act.get("category") or "profile").strip()
        content = str(act.get("content") or "").strip()
        mem_id = str(act.get("memory_id") or "").strip()

        if op == "delete" and mem_id:
            code, _ = store.delete_memory(mem_id)
            if code == 200:
                deleted += 1
                details.append({"op": "delete", "id": mem_id})
        elif op in ("add", "update") and content:
            target_id = mem_id if op == "update" else ""
            code, resp = store.create_or_update_memory(
                content=content,
                category=cat,
                memory_id=target_id,
                source="ai",
                source_conv_id=conv_id,
                reject_secrets=True,
            )
            if code < 400:
                m = resp["memory"]
                if resp.get("updated"):
                    updated += 1
                    details.append({"op": "update", "id": m["id"], "content": m["content"]})
                else:
                    added += 1
                    details.append({"op": "add", "id": m["id"], "content": m["content"]})

    if added or updated or deleted:
        log(
            f"[memory-extract] user={store.user_id} conv={conv_id} run={run_id or '-'} "
            f"model={used_model} add={added} update={updated} delete={deleted}"
        )
    out: dict[str, Any] = {
        "ok": True,
        "model": used_model,
        "added": added,
        "updated": updated,
        "deleted": deleted,
        "actions": details,
    }
    if project_id:
        out["project_memory"] = extract_and_apply_project(store, project_id, conv_id, run_id=run_id)
    return out


def schedule_extraction(store, conv_id: str, run_id: str = "") -> None:
    """后台守护线程异步执行记忆提炼，带去重锁与短冷却，绝不阻塞主流程。"""
    if not conv_id:
        return
    key = (store.user_id, conv_id)
    now = time.monotonic()
    with _inflight_lock:
        if key in _inflight_keys:
            return
        if now - _last_run_at.get(key, 0.0) < _COOLDOWN_SEC:
            return
        _inflight_keys.add(key)
        _last_run_at[key] = now

    def _worker():
        try:
            extract_and_apply(store, conv_id, run_id=run_id, force=False)
        except Exception as e:
            log(f"[memory-extract] user={store.user_id} conv={conv_id} err={type(e).__name__}: {e}")
        finally:
            with _inflight_lock:
                _inflight_keys.discard(key)

    threading.Thread(target=_worker, daemon=True, name=f"mem-extract-{store.user_id}").start()


# ---- 2) 对话自动生成简洁标题 ----

def _clean_generated_title(raw: str) -> str:
    s = (raw or "").strip()
    if not s:
        return ""
    s = re.sub(r"^```[a-zA-Z]*\s*", "", s)
    s = re.sub(r"\s*```$", "", s)
    first_line = next((ln.strip() for ln in s.splitlines() if ln.strip()), "")
    s = re.sub(r"^(?:标题|Title)\s*[：:]\s*", "", first_line, flags=re.I)
    s = re.sub(r"[。！？!?，,；;：:]+$", "", s).strip()
    s = s.strip("\"'`“”‘’「」『』《》").strip()
    s = re.sub(r"[。！？!?，,；;：:]+$", "", s).strip()
    s = " ".join(s.split())
    return s[:24]


def generate_and_apply_title(
    store,
    conv_id: str,
    user_text: str,
    assistant_text: str = "",
    attachments: list[dict] | None = None,
) -> dict[str, Any]:
    """用快模型为新对话生成简洁标题，严格尊重手动重命名（title_source='manual'）。"""
    conv = store.q1(
        "SELECT id, title, COALESCE(title_source, 'default') AS title_source, COALESCE(ephemeral, 0) AS ephemeral FROM conversations WHERE id=?",
        (conv_id,),
    )
    if not conv:
        return {"ok": False, "skipped": "not_found"}
    if conv.get("ephemeral"):
        return {"ok": True, "skipped": "ephemeral"}
    if conv.get("title_source") in ("manual", "ai"):
        return {"ok": True, "skipped": conv.get("title_source")}

    parts: list[str] = []
    ut = strip_hidden(user_text or "").strip()
    if ut:
        parts.append("用户：" + ut[:600])
    if attachments:
        names = [str(a.get("name") or "").strip() for a in attachments[:4] if isinstance(a, dict)]
        names = [n for n in names if n]
        if names:
            parts.append("附件：" + "、".join(names))
    at = strip_hidden(assistant_text or "").strip()
    if at:
        parts.append("回复摘要：" + at[:500])
    if not parts:
        return {"ok": True, "skipped": "empty"}

    raw, used_model, err, usage = call_fast_llm_with_usage(
        _TITLE_SYSTEM, "\n".join(parts), json_mode=False, max_tokens=64
    )
    if err == "no_token":
        return {"ok": False, "skipped": "no_token"}
    if not used_model:
        log(f"[title-gen] user={store.user_id} conv={conv_id} failed: {err}")
        return {"ok": False, "error": err}
    _record_aux_usage(store, source="title", used_model=used_model, usage=usage, conv_id=conv_id)

    title = _clean_generated_title(raw)
    if not title or title == "新对话":
        return {"ok": True, "skipped": "invalid_title"}

    with store.lock:
        cur = store.q1(
            "SELECT COALESCE(title_source, 'default') AS title_source FROM conversations WHERE id=?",
            (conv_id,),
        )
        if not cur or cur.get("title_source") == "manual":
            return {"ok": True, "skipped": "manual"}
        store.db.execute(
            "UPDATE conversations SET title=?, title_source='ai' WHERE id=? AND COALESCE(title_source, 'default') != 'manual'",
            (title, conv_id),
        )
    log(f"[title-gen] user={store.user_id} conv={conv_id} model={used_model} title={title}")
    return {"ok": True, "model": used_model, "title": title}


def schedule_title_generation(
    store,
    conv_id: str,
    user_text: str,
    assistant_text: str = "",
    attachments: list[dict] | None = None,
) -> None:
    """后台异步生成对话标题（按 conv_id 去重防并发）。"""
    if not conv_id:
        return
    key = (store.user_id, conv_id)
    with _title_inflight_lock:
        if key in _title_inflight_keys:
            return
        _title_inflight_keys.add(key)

    def _worker():
        try:
            generate_and_apply_title(
                store,
                conv_id,
                user_text=user_text,
                assistant_text=assistant_text,
                attachments=attachments,
            )
        except Exception as e:
            log(f"[title-gen] user={store.user_id} conv={conv_id} err={type(e).__name__}: {e}")
        finally:
            with _title_inflight_lock:
                _title_inflight_keys.discard(key)

    threading.Thread(target=_worker, daemon=True, name=f"title-gen-{store.user_id}").start()
