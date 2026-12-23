"""声明式原生界面（SDUI）协议校验与归一化模块（emit_ui）。

通过白名单原子组件 + 语义 Design Tokens 约束，让智能体输出极简、克制、
零审美崩坏的原生 SwiftUI + Swift Charts 交互界面，同时支持端侧即时状态切换
（set_state + when）与唤醒续跑（submit）。
"""
from __future__ import annotations

import json
import uuid
from typing import Any

from ._common import _normalize_option_item

MAX_SDUI_DEPTH = 6
MAX_SDUI_NODES = 80
MAX_CHART_POINTS = 60

_NODE_TYPE_ALIASES: dict[str, str] = {
    "vstack": "vstack",
    "column": "vstack",
    "col": "vstack",
    "stack": "vstack",
    "hstack": "hstack",
    "row": "hstack",
    "grid": "grid",
    "box": "box",
    "card": "box",
    "section": "box",
    "group": "box",
    "divider": "divider",
    "separator": "divider",
    "hr": "divider",
    "text": "text",
    "label": "text",
    "markdown": "text",
    "metric": "metric",
    "stat": "metric",
    "kpi": "metric",
    "kv": "kv",
    "key_value": "kv",
    "badge": "badge",
    "tag": "badge",
    "pill": "badge",
    "chip": "badge",
    "progress": "progress",
    "bar": "progress",
    "chart": "chart",
    "graph": "chart",
    "toggle": "toggle",
    "switch": "toggle",
    "checkbox": "toggle",
    "check": "toggle",
    "choice": "choice",
    "select": "choice",
    "radio": "choice",
    "segmented": "choice",
    "chips": "choice",
    "slider": "slider",
    "range": "slider",
    "input": "input",
    "text_input": "input",
    "textfield": "input",
    "textarea": "input",
    "button": "button",
    "btn": "button",
}

_TONE_ALIASES: dict[str, str] = {
    "primary": "primary",
    "default": "primary",
    "ink": "primary",
    "secondary": "secondary",
    "muted": "muted",
    "tertiary": "muted",
    "accent": "accent",
    "success": "success",
    "positive": "success",
    "green": "success",
    "warning": "warning",
    "amber": "warning",
    "orange": "warning",
    "danger": "danger",
    "destructive": "danger",
    "error": "danger",
    "negative": "danger",
    "red": "danger",
}

_SPACING_VALUES = {"xs", "sm", "md", "lg"}
_TEXT_STYLES = {"title", "headline", "body", "caption", "mono"}
_SURFACE_VALUES = {"card", "subtle", "none"}
_BUTTON_STYLES = {"primary", "secondary", "destructive"}
_CHART_KINDS = {"line", "bar", "area"}


def _norm_tone(raw: Any, default: str = "primary") -> str:
    s = str(raw or "").strip().lower()
    return _TONE_ALIASES.get(s, default)


def _norm_when(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    for op in ("eq", "neq"):
        val = raw.get(op)
        if isinstance(val, list) and len(val) == 2 and str(val[0] or "").strip():
            return {op: [str(val[0]).strip()[:60], val[1]]}
    for op in ("truthy", "falsy"):
        val = raw.get(op)
        if isinstance(val, str) and val.strip():
            return {op: val.strip()[:60]}
    return None


def _norm_action(raw: Any) -> dict[str, Any] | None:
    if isinstance(raw, str):
        s = raw.strip().lower()
        if s == "submit":
            return {"type": "submit", "summary": ""}
        return None
    if not isinstance(raw, dict):
        return None
    atype = str(raw.get("type") or "").strip().lower()
    if atype in ("set_state", "setstate", "patch"):
        patch = raw.get("patch")
        if not isinstance(patch, dict) or not patch:
            # 容错 1：{"type": "set_state", "key": "tab", "value": "detail"}
            k = str(raw.get("key") or raw.get("bind") or "").strip()
            if k:
                patch = {k: raw.get("value")}
            else:
                # 容错 2：{"type": "set_state", "tab": "detail"}
                extra = {
                    str(ek).strip()[:60]: ev
                    for ek, ev in raw.items()
                    if ek not in ("type", "patch", "key", "bind", "value") and str(ek).strip()
                }
                patch = extra if extra else None
        if not isinstance(patch, dict) or not patch:
            return None
        clean_patch = {str(k).strip()[:60]: v for k, v in list(patch.items())[:20] if str(k).strip()}
        return {"type": "set_state", "patch": clean_patch} if clean_patch else None
    if atype in ("toggle_state", "toggle"):
        k = str(raw.get("key") or raw.get("bind") or "").strip()[:60]
        return {"type": "toggle_state", "key": k} if k else None
    if atype == "submit":
        return {"type": "submit", "summary": str(raw.get("summary") or "").strip()[:240]}
    if atype == "copy":
        txt = str(raw.get("text") or raw.get("value") or "").strip()[:4000]
        return {"type": "copy", "text": txt} if txt else None
    if atype in ("open_url", "url", "link"):
        u = str(raw.get("url") or raw.get("href") or "").strip()[:1000]
        if u.lower().startswith(("http://", "https://")):
            return {"type": "open_url", "url": u}
        return None
    return None


def _norm_chart_series(raw: Any) -> list[dict[str, Any]]:
    if not isinstance(raw, list):
        return []
    out: list[dict[str, Any]] = []
    for i, pt in enumerate(raw[:MAX_CHART_POINTS]):
        if isinstance(pt, dict):
            x_val = pt.get("x")
            if x_val is None:
                x_val = pt.get("label") if pt.get("label") is not None else pt.get("date")
            y_val = pt.get("y")
            if y_val is None:
                y_val = pt.get("value")
            if y_val is None:
                continue
            try:
                y_num = float(y_val)
            except (TypeError, ValueError):
                continue
            item: dict[str, Any] = {
                "x": str(x_val if x_val is not None else i + 1).strip()[:24],
                "y": round(y_num, 6),
            }
            grp = pt.get("group") or pt.get("series")
            if grp is not None and str(grp).strip():
                item["group"] = str(grp).strip()[:32]
            out.append(item)
        elif isinstance(pt, (int, float)):
            out.append({"x": str(i + 1), "y": round(float(pt), 6)})
    return out


def _normalize_node(
    raw: Any,
    *,
    depth: int,
    counter: list[int],
    seed_state: dict[str, Any],
    choice_aliases: dict[str, dict[str, str]],
) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    if depth > MAX_SDUI_DEPTH:
        raise ValueError(f"组件嵌套深度超过上限（最多 {MAX_SDUI_DEPTH} 层）。")
    counter[0] += 1
    if counter[0] > MAX_SDUI_NODES:
        raise ValueError(f"组件总节点数超过上限（最多 {MAX_SDUI_NODES} 个）。")

    raw_type = str(raw.get("type") or "").strip().lower()
    ntype = _NODE_TYPE_ALIASES.get(raw_type)
    if not ntype:
        # 未知节点降级为纯文本（若含文本信息），否则忽略
        fallback_txt = str(raw.get("text") or raw.get("label") or raw.get("title") or "").strip()[:300]
        if not fallback_txt:
            return None
        ntype = "text"
        raw = {"type": "text", "text": fallback_txt, "style": "body", "tone": "secondary"}

    nid = str(raw.get("id") or f"n_{counter[0]}").strip()[:40] or f"n_{counter[0]}"
    node: dict[str, Any] = {"id": nid, "type": ntype}
    when = _norm_when(raw.get("when"))
    if when:
        node["when"] = when

    # ---- 布局节点 ----
    if ntype in ("vstack", "hstack", "grid", "box"):
        raw_children = raw.get("children")
        if not isinstance(raw_children, list):
            raw_children = raw.get("items") if isinstance(raw.get("items"), list) else []
        children: list[dict[str, Any]] = []
        for ch in raw_children:
            norm_ch = _normalize_node(
                ch, depth=depth + 1, counter=counter, seed_state=seed_state, choice_aliases=choice_aliases
            )
            if norm_ch is not None:
                children.append(norm_ch)
        if not children:
            return None
        node["children"] = children
        sp = str(raw.get("spacing") or "sm").strip().lower()
        node["spacing"] = sp if sp in _SPACING_VALUES else "sm"
        if ntype == "grid":
            try:
                cols = int(raw.get("columns") or 2)
            except (TypeError, ValueError):
                cols = 2
            node["columns"] = max(2, min(cols, 3))
        elif ntype == "box":
            surf = str(raw.get("surface") or "subtle").strip().lower()
            node["surface"] = surf if surf in _SURFACE_VALUES else "subtle"
            if raw.get("title") is not None and str(raw.get("title")).strip():
                node["title"] = str(raw.get("title")).strip()[:60]
        elif ntype == "hstack":
            if raw.get("wrap"):
                node["wrap"] = True
        return node

    if ntype == "divider":
        return node

    # ---- 展示节点 ----
    if ntype == "text":
        txt = str(raw.get("text") if raw.get("text") is not None else (raw.get("value") or raw.get("label") or "")).strip()[:2000]
        if not txt:
            return None
        st = str(raw.get("style") or "body").strip().lower()
        node["text"] = txt
        node["style"] = st if st in _TEXT_STYLES else "body"
        node["tone"] = _norm_tone(raw.get("tone"), "primary")
        if raw.get("lines") is not None:
            try:
                node["lines"] = max(1, min(int(raw["lines"]), 12))
            except (TypeError, ValueError):
                pass
        return node

    if ntype == "metric":
        lbl = str(raw.get("label") or raw.get("title") or "").strip()[:60]
        val = str(raw.get("value") if raw.get("value") is not None else "-").strip()[:60]
        if not lbl and not val:
            return None
        node["label"] = lbl
        node["value"] = val
        if raw.get("delta") is not None and str(raw.get("delta")).strip():
            node["delta"] = str(raw.get("delta")).strip()[:32]
        node["tone"] = _norm_tone(raw.get("tone"), "primary")
        return node

    if ntype == "kv":
        lbl = str(raw.get("label") or raw.get("key") or "").strip()[:60]
        val = str(raw.get("value") if raw.get("value") is not None else "").strip()[:180]
        if not lbl and not val:
            return None
        node["label"] = lbl
        node["value"] = val
        node["tone"] = _norm_tone(raw.get("tone"), "primary")
        return node

    if ntype == "badge":
        txt = str(raw.get("text") or raw.get("label") or "").strip()[:40]
        if not txt:
            return None
        node["text"] = txt
        node["tone"] = _norm_tone(raw.get("tone"), "secondary")
        return node

    if ntype == "progress":
        lbl = str(raw.get("label") or raw.get("title") or "").strip()[:60]
        try:
            v = float(raw.get("value") or 0.0)
        except (TypeError, ValueError):
            v = 0.0
        if v > 1.0 and v <= 100.0:
            v = v / 100.0
        node["label"] = lbl
        node["value"] = round(max(0.0, min(v, 1.0)), 4)
        if raw.get("detail") is not None and str(raw.get("detail")).strip():
            node["detail"] = str(raw.get("detail")).strip()[:60]
        node["tone"] = _norm_tone(raw.get("tone"), "primary")
        return node

    if ntype == "chart":
        series = _norm_chart_series(raw.get("series") if raw.get("series") is not None else raw.get("data"))
        if not series:
            return None
        kind = str(raw.get("kind") or "line").strip().lower()
        node["kind"] = kind if kind in _CHART_KINDS else "line"
        node["series"] = series
        try:
            h = int(raw.get("height") or 140)
        except (TypeError, ValueError):
            h = 140
        node["height"] = max(90, min(h, 240))
        if raw.get("title") is not None and str(raw.get("title")).strip():
            node["title"] = str(raw.get("title")).strip()[:60]
        if raw.get("unit") is not None and str(raw.get("unit")).strip():
            node["unit"] = str(raw.get("unit")).strip()[:16]
        return node

    # ---- 交互节点 ----
    if ntype == "toggle":
        bind = str(raw.get("bind") or raw.get("key") or nid).strip()[:60]
        lbl = str(raw.get("label") or raw.get("text") or bind).strip()[:100]
        node["bind"] = bind
        node["label"] = lbl
        if raw.get("detail") is not None and str(raw.get("detail")).strip():
            node["detail"] = str(raw.get("detail")).strip()[:160]
        is_check = raw_type in ("checkbox", "check") or str(raw.get("style") or "").strip().lower() == "check"
        node["style"] = "check" if is_check else "switch"
        if bind not in seed_state:
            default_b = raw.get("default") if "default" in raw else raw.get("checked")
            if default_b is not None:
                seed_state[bind] = bool(default_b)
        return node

    if ntype == "choice":
        bind = str(raw.get("bind") or raw.get("key") or nid).strip()[:60]
        raw_opts = raw.get("options")
        opts_clean: list[str] = []
        alias_map: dict[str, str] = {}
        seen: set[str] = set()
        if isinstance(raw_opts, list):
            for o in raw_opts:
                olbl, aliases = _normalize_option_item(o)
                if not olbl or olbl in seen:
                    continue
                seen.add(olbl)
                opts_clean.append(olbl)
                for a in aliases:
                    alias_map.setdefault(a, olbl)
                if len(opts_clean) >= 16:
                    break
        if not opts_clean:
            return None
        multi = bool(raw.get("multi"))
        node["bind"] = bind
        if raw.get("label") is not None and str(raw.get("label")).strip():
            node["label"] = str(raw.get("label")).strip()[:80]
        node["options"] = opts_clean
        node["multi"] = multi
        if alias_map:
            choice_aliases.setdefault(bind, {}).update(alias_map)
        if bind not in seed_state:
            raw_def = raw.get("default")
            if raw_def is not None:
                if multi:
                    seq = raw_def if isinstance(raw_def, list) else [raw_def]
                    mapped = []
                    for item in seq:
                        dl, da = _normalize_option_item(item)
                        m = next((alias_map[a] for a in da if a in alias_map), None) or dl
                        if m and m not in mapped:
                            mapped.append(m)
                    seed_state[bind] = mapped
                else:
                    dl, da = _normalize_option_item(raw_def)
                    seed_state[bind] = next((alias_map[a] for a in da if a in alias_map), None) or dl
            elif not multi:
                seed_state[bind] = opts_clean[0]
        return node

    if ntype == "slider":
        bind = str(raw.get("bind") or raw.get("key") or nid).strip()[:60]
        lbl = str(raw.get("label") or bind).strip()[:80]
        try:
            lo = float(raw.get("min") if raw.get("min") is not None else 0.0)
            hi = float(raw.get("max") if raw.get("max") is not None else 100.0)
            step = float(raw.get("step") if raw.get("step") is not None else 1.0)
        except (TypeError, ValueError):
            lo, hi, step = 0.0, 100.0, 1.0
        if hi <= lo:
            hi = lo + 10.0
        if step <= 0:
            step = 1.0
        node["bind"] = bind
        node["label"] = lbl
        node["min"] = lo
        node["max"] = hi
        node["step"] = step
        if raw.get("unit") is not None and str(raw.get("unit")).strip():
            node["unit"] = str(raw.get("unit")).strip()[:16]
        if bind not in seed_state:
            try:
                dval = float(raw.get("default") if raw.get("default") is not None else lo)
            except (TypeError, ValueError):
                dval = lo
            seed_state[bind] = max(lo, min(hi, dval))
        return node

    if ntype == "input":
        bind = str(raw.get("bind") or raw.get("key") or nid).strip()[:60]
        node["bind"] = bind
        if raw.get("label") is not None and str(raw.get("label")).strip():
            node["label"] = str(raw.get("label")).strip()[:80]
        if raw.get("placeholder") is not None and str(raw.get("placeholder")).strip():
            node["placeholder"] = str(raw.get("placeholder")).strip()[:80]
        node["multiline"] = bool(raw.get("multiline") or raw_type == "textarea")
        if bind not in seed_state and raw.get("default") is not None:
            seed_state[bind] = str(raw.get("default"))
        return node

    # ---- 动作按钮 ----
    if ntype == "button":
        lbl = str(raw.get("label") or raw.get("text") or "确认").strip()[:40]
        action = _norm_action(raw.get("action"))
        if not action:
            return None
        st = str(raw.get("style") or "secondary").strip().lower()
        node["label"] = lbl
        node["style"] = st if st in _BUTTON_STYLES else "secondary"
        if raw.get("icon") is not None and str(raw.get("icon")).strip():
            node["icon"] = str(raw.get("icon")).strip()[:40]
        node["action"] = action
        return node

    return None


def _rewrite_choice_aliases(
    node: dict[str, Any],
    choice_aliases: dict[str, dict[str, str]],
) -> None:
    """将 when 条件和 set_state 补丁里引用的 choice 英文 value 别名统一映射为展示文案，防止点击切换后 when 失配。"""
    if not choice_aliases:
        return
    when = node.get("when")
    if isinstance(when, dict):
        for op in ("eq", "neq"):
            pair = when.get(op)
            if isinstance(pair, list) and len(pair) == 2 and isinstance(pair[0], str):
                amap = choice_aliases.get(pair[0])
                if amap and isinstance(pair[1], str) and pair[1] in amap:
                    pair[1] = amap[pair[1]]
    action = node.get("action")
    if isinstance(action, dict) and action.get("type") == "set_state" and isinstance(action.get("patch"), dict):
        for k, v in list(action["patch"].items()):
            amap = choice_aliases.get(k)
            if amap and isinstance(v, str) and v in amap:
                action["patch"][k] = amap[v]
    for ch in node.get("children") or []:
        if isinstance(ch, dict):
            _rewrite_choice_aliases(ch, choice_aliases)


def build_sdui_card(
    *,
    title: str = "界面卡片",
    ui_json: str = "{}",
    description: str = "",
    scope: str = "session",
    artifact_id: str = "",
) -> tuple[dict | None, str]:
    """校验并构造原生声明式 SDUI 卡片（type='sdui', mode='synced'）。"""
    clean_title = (title or "界面卡片").strip()[:60] or "界面卡片"
    desc = (description or "").strip()[:240]
    c_scope = (scope or "session").strip().lower()
    target_aid = (artifact_id or "").strip()
    if c_scope not in ("session", "account"):
        c_scope = "account" if target_aid else "session"
    if target_aid:
        c_scope = "account"

    try:
        parsed = json.loads((ui_json or "{}").strip())
    except Exception as e:
        return None, f"创建原生界面失败：ui_json 解析失败（{e}）。"

    seed_state: dict[str, Any] = {}
    if isinstance(parsed, list):
        raw_root: Any = {"type": "vstack", "spacing": "sm", "children": parsed}
    elif isinstance(parsed, dict):
        if isinstance(parsed.get("state"), dict):
            seed_state = {
                str(k).strip()[:60]: v
                for k, v in list(parsed["state"].items())[:40]
                if str(k).strip()
            }
        if isinstance(parsed.get("root"), dict):
            raw_root = parsed["root"]
        elif parsed.get("type"):
            raw_root = parsed
        elif isinstance(parsed.get("children"), list):
            raw_root = {"type": "vstack", "spacing": "sm", "children": parsed["children"]}
        else:
            return None, "创建原生界面失败：ui_json 需包含 root 节点对象或有效的 type 字段。"
    else:
        return None, "创建原生界面失败：ui_json 必须是 JSON 对象或组件数组。"

    counter = [0]
    choice_aliases: dict[str, dict[str, str]] = {}
    try:
        root = _normalize_node(
            raw_root, depth=1, counter=counter, seed_state=seed_state, choice_aliases=choice_aliases
        )
    except ValueError as ve:
        return None, f"创建原生界面失败：{ve}"

    if root is None:
        return None, "创建原生界面失败：未解析到有效组件节点（请检查 type 与必填字段）。"

    if choice_aliases:
        for k, amap in choice_aliases.items():
            if k in seed_state:
                sv = seed_state[k]
                if isinstance(sv, str) and sv in amap:
                    seed_state[k] = amap[sv]
                elif isinstance(sv, list):
                    seed_state[k] = [amap.get(x, x) if isinstance(x, str) else x for x in sv]
        _rewrite_choice_aliases(root, choice_aliases)

    card = {
        "id": target_aid or ("u_" + uuid.uuid4().hex[:10]),
        "type": "sdui",
        "mode": "synced",
        "scope": c_scope,
        "status": "open",
        "title": clean_title,
        "description": desc or None,
        "items": [],
        "ui": root,
        "state": seed_state,
        "state_rev": 1,
        "content_rev": 1,
    }
    note = (
        "已原地更新账号工作台原生界面"
        if target_aid
        else ("已发布到账号工作台原生界面" if c_scope == "account" else "已渲染原生界面卡片")
    )
    return card, f"{note}「{clean_title}」（id={card['id']}，{counter[0]} 个节点）。"
