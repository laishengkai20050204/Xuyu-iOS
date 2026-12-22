"""Modelflare 实时定价表拉取、分组倍率与长上下文阶梯计费工具。"""
from __future__ import annotations

import json
import os
import threading
import time
import urllib.request
from typing import Any

# (input_per_1m, cached_input_per_1m, cache_write_per_1m, output_per_1m) in USD
_DEFAULT_RATES: tuple[float, float, float, float] = (0.16, 0.008, 0.20, 0.80)
_DEFAULT_CNY_RATE = 6.64
_CACHE_TTL_SEC = 6 * 3600

# 内置 Modelflare 实时快照兜底（与 GET https://modelflare.dev/api/pricing 对齐，离线/单测可确定复现）
_FALLBACK_GROUP_RATIOS: dict[str, float] = {
    "openai-award": 0.03,
    "openai-stable": 0.08,
    "openai-premium": 0.13,
    "openai-enterprise": 0.5,
    "openai-first-topup": 0.015,
    "claude-first-topup": 0.1,
    "claude-tmp": 0.15,
    "claude-tmp-cheap": 0.15,
    "claude-award": 0.25,
    "claude-stable": 0.315,
    "claude-premium": 0.5,
    "claude-enterprise": 0.8,
    "gemini-stable": 0.15,
    "gemini-premium": 0.7,
    "gemini-enterprise": 0.9,
    "deepseek-award": 0.35,
    "deepseek-stable": 0.6,
    "glm-award": 0.35,
    "glm-stable": 0.5,
    "kimi-award": 0.35,
    "kimi-stable": 0.65,
    "grok-award": 0.01,
    "grok-stable": 0.12,
    "qwen-stable": 0.8,
    "minimax-stable": 0.6,
    "mimo-stable": 0.6,
}

# (input_price, completion_ratio, cache_ratio, create_cache_ratio, enable_groups, optional long_context tier)
_FALLBACK_MODELS: dict[str, dict[str, Any]] = {
    "gpt-6.2-sol": {
        "input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (4.0, 0.2, 5.0, 15.0),
    },
    "gpt-6.1-sol": {
        "input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (4.0, 0.2, 5.0, 15.0),
    },
    "gpt-6-sol": {
        "input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (4.0, 0.4, 5.0, 15.0),
    },
    "gpt-6-luna": {
        "input_price": 0.25, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (0.5, 0.05, 0.625, 1.875),
    },
    "gpt-6.1-terra": {
        "input_price": 1.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (2.0, 0.1, 2.5, 7.5),
    },
    "gpt-6.2-astra": {
        "input_price": 8.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (16.0, 0.8, 20.0, 60.0),
    },
    "gpt-6.3-astra": {
        "input_price": 8.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
        "long_context_threshold": 272_000,
        "long_context_prices": (16.0, 0.8, 20.0, 60.0),
    },
    "gpt-6-astra": {
        "input_price": 10.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
    },
    "gpt-5.6-sol": {
        "input_price": 5.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
    },
    "gpt-5.6-terra": {
        "input_price": 2.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
    },
    "gpt-5.5": {
        "input_price": 5.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25,
        "enable_groups": ["openai-stable", "openai-award", "openai-premium", "openai-enterprise", "openai-first-topup"],
    },
    "claude-opus-5-6": {"input_price": 4.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "claude-sonnet-5-6": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "claude-opus-5-5": {"input_price": 4.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "claude-sonnet-5-5": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "claude-opus-5": {"input_price": 5.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "claude-haiku-5-5": {"input_price": 0.1, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "claude-haiku-4-5": {"input_price": 1.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable", "claude-first-topup"]},
    "gemini-3.5-flash-lite": {"input_price": 0.3, "completion_ratio": 8.3333, "cache_ratio": 0.1, "create_cache_ratio": 3.3333, "enable_groups": ["gemini-stable"]},
    "gemini-3.8-flash": {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.7-flash": {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.6-flash": {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.5-flash": {"input_price": 1.5, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.1-pro-preview": {
        "input_price": 2.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 2.25,
        "enable_groups": ["gemini-stable"],
        "long_context_threshold": 200_000,
        "long_context_prices": (4.0, 0.4, 4.5, 18.0),
    },
}

_cache_lock = threading.Lock()
_live_cache: dict[str, Any] = {
    "fetched_at": 0.0,
    "base": "",
    "cny_rate": _DEFAULT_CNY_RATE,
    "group_ratios": dict(_FALLBACK_GROUP_RATIOS),
    "models": dict(_FALLBACK_MODELS),
}

_ENV_OVERRIDES_RAW: str | None = None
_ENV_OVERRIDES: dict[str, tuple[float, float, float, float]] = {}


def _upstream_base() -> str:
    base = (os.getenv("ANTHROPIC_BASE_URL") or os.getenv("OPENAI_BASE_URL") or "https://modelflare.dev").strip().rstrip("/")
    if base.endswith("/v1"):
        base = base[:-3].rstrip("/")
    return base or "https://modelflare.dev"


def is_modelflare_upstream() -> bool:
    return "modelflare" in _upstream_base().lower()


def _load_env_overrides() -> dict[str, tuple[float, float, float, float]]:
    global _ENV_OVERRIDES_RAW, _ENV_OVERRIDES
    raw = (os.getenv("XUYU_MODEL_PRICES_JSON") or "").strip()
    if raw == _ENV_OVERRIDES_RAW:
        return _ENV_OVERRIDES
    parsed: dict[str, tuple[float, float, float, float]] = {}
    if raw:
        try:
            obj = json.loads(raw)
            if isinstance(obj, dict):
                for key, val in obj.items():
                    if not isinstance(val, dict):
                        continue
                    in_r = float(val.get("input") or 0.0)
                    cached_r = float(val.get("cached") if val.get("cached") is not None else in_r * 0.1)
                    cw_r = float(val.get("cache_write") if val.get("cache_write") is not None else in_r)
                    out_r = float(val.get("output") or 0.0)
                    parsed[str(key).strip().lower()] = (in_r, cached_r, cw_r, out_r)
        except Exception:
            pass
    _ENV_OVERRIDES_RAW = raw
    _ENV_OVERRIDES = parsed
    return parsed


def _parse_long_context_tier(item: dict[str, Any]) -> tuple[int, tuple[float, float, float, float] | None]:
    rules = item.get("pricing_rules")
    if not isinstance(rules, dict):
        return 0, None
    tiers = rules.get("tiers")
    if not isinstance(tiers, list) or len(tiers) < 2:
        return 0, None
    threshold = 0
    long_prices: tuple[float, float, float, float] | None = None
    for tier in tiers:
        if not isinstance(tier, dict):
            continue
        conds = tier.get("conditions")
        if isinstance(conds, list):
            for c in conds:
                if (
                    isinstance(c, dict)
                    and c.get("metric") == "input_context_tokens"
                    and c.get("operator") == "<="
                ):
                    try:
                        val = int(c.get("value") or 0)
                        if val > 0:
                            threshold = val
                    except (TypeError, ValueError):
                        pass
        label = str(tier.get("label") or "").lower()
        up = tier.get("unit_prices")
        if isinstance(up, dict) and (label == "long_context" or conds is None):
            try:
                in_p = float(up.get("input") or 0.0)
                if in_p > 0:
                    cr_p = float(up.get("cache_read") if up.get("cache_read") is not None else in_p * 0.1)
                    cw_p = float(up.get("cache_write") if up.get("cache_write") is not None else in_p * 1.25)
                    out_p = float(up.get("output") or 0.0)
                    long_prices = (in_p, cr_p, cw_p, out_p)
            except (TypeError, ValueError):
                pass
    if threshold > 0 and long_prices is not None:
        return threshold, long_prices
    return 0, None


def _get_pricing_snapshot() -> dict[str, Any]:
    if os.getenv("XUYU_PRICING_OFFLINE") == "1" or not is_modelflare_upstream():
        return {
            "cny_rate": _DEFAULT_CNY_RATE,
            "group_ratios": _FALLBACK_GROUP_RATIOS,
            "models": _FALLBACK_MODELS,
        }

    base = _upstream_base()
    now = time.monotonic()
    with _cache_lock:
        if (
            _live_cache["base"] == base
            and _live_cache["fetched_at"] > 0.0
            and (now - _live_cache["fetched_at"]) < _CACHE_TTL_SEC
        ):
            return _live_cache

    fetched_models: dict[str, dict[str, Any]] = {}
    fetched_groups: dict[str, float] = {}
    fetched_cny = _DEFAULT_CNY_RATE
    ok = False
    try:
        req = urllib.request.Request(
            f"{base}/api/pricing",
            headers={"User-Agent": "xuyu-backend"},
        )
        with urllib.request.urlopen(req, timeout=8) as r:
            data = json.loads(r.read().decode("utf-8", "ignore"))
        raw_gr = data.get("group_ratio")
        if isinstance(raw_gr, dict):
            for gk, gv in raw_gr.items():
                try:
                    fv = float(gv)
                    if fv > 0:
                        fetched_groups[str(gk).strip().lower()] = fv
                except (TypeError, ValueError):
                    pass
        # group_definitions 包含非公开活动分组（如 openai-first-topup 0.015 / claude-first-topup 0.1）
        for gdef in data.get("group_definitions") or []:
            if not isinstance(gdef, dict):
                continue
            gid = str(gdef.get("id") or "").strip().lower()
            if not gid:
                continue
            try:
                gv = float(gdef.get("ratio") or 0.0)
                if gv > 0:
                    fetched_groups[gid] = gv
            except (TypeError, ValueError):
                pass
        raw_cny = data.get("pricing_cny_rate")
        if raw_cny is not None:
            try:
                fc = float(raw_cny)
                if fc > 0:
                    fetched_cny = fc
            except (TypeError, ValueError):
                pass
        for item in data.get("data") or []:
            if not isinstance(item, dict):
                continue
            mname = str(item.get("model_name") or "").strip().lower()
            if not mname:
                continue
            try:
                ip = float(item.get("input_price") or 0.0)
            except (TypeError, ValueError):
                continue
            if ip <= 0:
                continue
            cr = float(item.get("completion_ratio") or 1.0)
            cache_r = float(item.get("cache_ratio")) if item.get("cache_ratio") is not None else 0.1
            cw_r = float(item.get("create_cache_ratio")) if item.get("create_cache_ratio") is not None else 1.25
            eg = [str(g).strip().lower() for g in (item.get("enable_groups") or []) if g]
            lc_thr, lc_prices = _parse_long_context_tier(item)
            entry_obj: dict[str, Any] = {
                "input_price": ip,
                "completion_ratio": cr,
                "cache_ratio": cache_r,
                "create_cache_ratio": cw_r,
                "enable_groups": eg,
            }
            if lc_thr > 0 and lc_prices is not None:
                entry_obj["long_context_threshold"] = lc_thr
                entry_obj["long_context_prices"] = lc_prices
            fetched_models[mname] = entry_obj
        ok = bool(fetched_models and fetched_groups)
    except Exception:
        ok = False

    with _cache_lock:
        if ok:
            merged_groups = dict(_FALLBACK_GROUP_RATIOS)
            merged_groups.update(fetched_groups)
            merged_models = dict(_FALLBACK_MODELS)
            merged_models.update(fetched_models)
            _live_cache.update({
                "fetched_at": now,
                "base": base,
                "cny_rate": fetched_cny,
                "group_ratios": merged_groups,
                "models": merged_models,
            })
        elif _live_cache["fetched_at"] == 0.0:
            # 失败时短暂缓存 5 分钟，避免高频请求反复超时
            _live_cache["fetched_at"] = now - _CACHE_TTL_SEC + 300
            _live_cache["base"] = base
        return _live_cache


def get_usd_to_cny() -> float:
    raw = (os.getenv("XUYU_USD_TO_CNY") or "").strip()
    if raw:
        try:
            v = float(raw)
            if v > 0:
                return v
        except ValueError:
            pass
    snap = _get_pricing_snapshot()
    return float(snap.get("cny_rate") or _DEFAULT_CNY_RATE)


# 兼容旧模块直接导入 USD_TO_CNY 常量的场景
USD_TO_CNY = _DEFAULT_CNY_RATE


def normalize_model_name(model: str) -> str:
    s = (model or "").strip()
    for pfx in ("openai-agent/", "codex-sdk/", "claude-agent/", "gemini/", "anthropic/", "responses/"):
        if s.lower().startswith(pfx):
            s = s[len(pfx):]
            break
    return s.strip().lower()


def _family_prefix(model_norm: str) -> str:
    if model_norm.startswith(("gpt-", "o1", "o3", "o4", "chatgpt-")):
        return "openai"
    if "claude" in model_norm:
        return "claude"
    if "gemini" in model_norm:
        return "gemini"
    if "deepseek" in model_norm:
        return "deepseek"
    if "glm" in model_norm:
        return "glm"
    if "kimi" in model_norm:
        return "kimi"
    if "grok" in model_norm:
        return "grok"
    if "qwen" in model_norm:
        return "qwen"
    if "minimax" in model_norm:
        return "minimax"
    if "mimo" in model_norm:
        return "mimo"
    return "openai"


def _select_group_ratio(
    model_norm: str,
    enable_groups: list[str],
    group_ratios: dict[str, float],
    group_override: str | None = None,
) -> tuple[str, float]:
    fam = _family_prefix(model_norm)
    prefs_raw = ((group_override or "").strip() or (os.getenv("XUYU_MODELFLARE_GROUP") or "").strip())
    if prefs_raw:
        prefs = [p.strip().lower() for p in prefs_raw.split(",") if p.strip()]
        for pref in prefs:
            if pref in group_ratios:
                if pref in enable_groups or pref.startswith(fam + "-"):
                    return pref, group_ratios[pref]
        if len(prefs) == 1 and prefs[0] in group_ratios and not enable_groups:
            return prefs[0], group_ratios[prefs[0]]

    stable_key = f"{fam}-stable"
    if stable_key in group_ratios and (not enable_groups or stable_key in enable_groups):
        return stable_key, group_ratios[stable_key]
    for g in enable_groups:
        if g.endswith("-stable") and g in group_ratios:
            return g, group_ratios[g]
    if stable_key in group_ratios:
        return stable_key, group_ratios[stable_key]
    return stable_key, 1.0


def _find_model_entry(norm: str, models: dict[str, dict[str, Any]]) -> dict[str, Any] | None:
    entry = models.get(norm)
    if entry is not None:
        return entry
    for mkey, ment in models.items():
        if norm.startswith(mkey) or mkey.startswith(norm):
            return ment
    return None


def _fallback_entry_for_family(norm: str) -> dict[str, Any]:
    fam = _family_prefix(norm)
    if fam == "openai":
        return {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]}
    if fam == "claude":
        ip = 4.0 if "opus" in norm else (0.1 if "haiku-5" in norm else (1.0 if "haiku" in norm else 2.0))
        return {"input_price": ip, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]}
    if fam == "gemini":
        if "flash-lite" in norm:
            return {"input_price": 0.3, "completion_ratio": 8.3333, "cache_ratio": 0.1, "create_cache_ratio": 3.3333, "enable_groups": ["gemini-stable"]}
        if "flash" in norm:
            return {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]}
        return {"input_price": 2.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 2.25, "enable_groups": ["gemini-stable"]}
    return {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": [f"{fam}-stable"]}


def lookup_group_ratio(model: str, *, group_override: str | None = None) -> tuple[str, float]:
    """返回模型在 Modelflare 生效的 (group_id, ratio)。"""
    norm = normalize_model_name(model)
    snap = _get_pricing_snapshot()
    models: dict[str, dict[str, Any]] = snap["models"]
    group_ratios: dict[str, float] = snap["group_ratios"]
    entry = _find_model_entry(norm, models) if norm else None
    eg = list((entry or {}).get("enable_groups") or [])
    return _select_group_ratio(norm or "gpt-6.2-sol", eg, group_ratios, group_override=group_override)


def _rates_from_entry(
    model_norm: str,
    entry: dict[str, Any],
    group_ratios: dict[str, float],
    *,
    context_tokens: int = 0,
    group_override: str | None = None,
    apply_group_ratio: bool = True,
) -> tuple[float, float, float, float]:
    lc_thr = int(entry.get("long_context_threshold") or 0)
    lc_prices = entry.get("long_context_prices")
    if context_tokens > 0 and lc_thr > 0 and context_tokens > lc_thr and lc_prices:
        in_p, cached_p, cw_p, out_p = lc_prices
    else:
        ip = float(entry["input_price"])
        cr = float(entry.get("completion_ratio") or 1.0)
        cache_r = float(entry.get("cache_ratio") if entry.get("cache_ratio") is not None else 0.1)
        cw_r = float(entry.get("create_cache_ratio") if entry.get("create_cache_ratio") is not None else 1.25)
        in_p, cached_p, cw_p, out_p = ip, ip * cache_r, ip * cw_r, ip * cr

    if not apply_group_ratio:
        return (in_p, cached_p, cw_p, out_p)

    eg = list(entry.get("enable_groups") or [])
    _, ratio = _select_group_ratio(model_norm, eg, group_ratios, group_override=group_override)
    return (in_p * ratio, cached_p * ratio, cw_p * ratio, out_p * ratio)


def lookup_rates(
    model: str,
    *,
    context_tokens: int = 0,
    group_override: str | None = None,
    apply_group_ratio: bool = True,
) -> tuple[float, float, float, float]:
    """返回 Modelflare (input_per_m, cached_input_per_m, cache_write_per_m, output_per_m) USD。"""
    norm = normalize_model_name(model)
    if not norm:
        return _DEFAULT_RATES

    if apply_group_ratio:
        overrides = _load_env_overrides()
        for key, rates in overrides.items():
            if key and key in norm:
                return rates

    snap = _get_pricing_snapshot()
    models: dict[str, dict[str, Any]] = snap["models"]
    group_ratios: dict[str, float] = snap["group_ratios"]

    entry = _find_model_entry(norm, models) or _fallback_entry_for_family(norm)
    return _rates_from_entry(
        norm,
        entry,
        group_ratios,
        context_tokens=context_tokens,
        group_override=group_override,
        apply_group_ratio=apply_group_ratio,
    )


def estimate_cost_usd(
    model: str,
    *,
    input_tokens: int = 0,
    cached_input_tokens: int = 0,
    cache_write_tokens: int = 0,
    output_tokens: int = 0,
    cached_included_in_input: bool = True,
    context_tokens: int = 0,
    group_override: str | None = None,
    apply_group_ratio: bool = True,
) -> float:
    """按 Modelflare 定价（含分组倍率与长上下文阶梯）估算金额（USD，保留 6 位小数）。"""
    in_tok = max(0, int(input_tokens or 0))
    cached_tok = max(0, int(cached_input_tokens or 0))
    cw_tok = max(0, int(cache_write_tokens or 0))
    out_tok = max(0, int(output_tokens or 0))
    if in_tok == 0 and cached_tok == 0 and cw_tok == 0 and out_tok == 0:
        return 0.0

    in_r, cached_r, cw_r, out_r = lookup_rates(
        model,
        context_tokens=context_tokens,
        group_override=group_override,
        apply_group_ratio=apply_group_ratio,
    )
    non_cached = max(0, in_tok - cached_tok) if cached_included_in_input else in_tok
    cost = (
        non_cached * in_r
        + cached_tok * cached_r
        + cw_tok * cw_r
        + out_tok * out_r
    ) / 1_000_000.0
    return round(cost, 6)


def enrich_stats_with_cost(
    stats: dict[str, Any] | None,
    fallback_model: str = "",
    *,
    group_override: str | None = None,
) -> dict[str, Any] | None:
    """为 stats 字典按 Modelflare v2 定价补齐/刷新费用；清除旧版无 token 的虚高官方原价。"""
    if not isinstance(stats, dict) or not stats:
        return stats
    out = dict(stats)
    model = str(out.get("model") or fallback_model or "").strip()
    existing = float(out.get("cost_usd") or 0.0)
    base_cost = float(out.get("base_cost_usd") or 0.0)
    in_tok = int(out.get("input_tokens") or 0)
    cached_tok = int(out.get("cached_input_tokens") or 0)
    out_tok = int(out.get("output_tokens") or 0)
    turns = max(1, int(out.get("turns") or 1))
    has_tokens = (in_tok > 0 or cached_tok > 0 or out_tok > 0)

    if is_modelflare_upstream():
        if base_cost > 0.0:
            _, ratio = lookup_group_ratio(model, group_override=group_override)
            out["cost_usd"] = round(base_cost * ratio, 6)
            out["cost_estimated"] = True
            out["pricing_provider"] = "modelflare-v2"
            return out
        if has_tokens:
            if existing <= 0.0 or group_override or out.get("pricing_provider") != "modelflare-v2":
                avg_ctx = in_tok // turns
                est = estimate_cost_usd(
                    model,
                    input_tokens=in_tok,
                    cached_input_tokens=cached_tok,
                    output_tokens=out_tok,
                    cached_included_in_input=True,
                    context_tokens=avg_ctx,
                    group_override=group_override,
                )
                if est > 0.0:
                    out["cost_usd"] = est
                    out["cost_estimated"] = True
                    out["pricing_provider"] = "modelflare-v2"
            return out
        # 无 token 的旧记录（例如早期 Claude SDK 直接吐出的 Anthropic 官方原价）在 Modelflare 下不准确，移除虚高值
        if out.get("pricing_provider") != "modelflare-v2":
            out.pop("cost_usd", None)
            out.pop("cost_estimated", None)
        return out

    if has_tokens and existing <= 0.0:
        est = estimate_cost_usd(
            model,
            input_tokens=in_tok,
            cached_input_tokens=cached_tok,
            output_tokens=out_tok,
            cached_included_in_input=True,
            context_tokens=in_tok // turns,
            group_override=group_override,
        )
        if est > 0.0:
            out["cost_usd"] = est
            out["cost_estimated"] = True
    elif existing > 0.0:
        out["cost_usd"] = round(existing, 6)
    return out
