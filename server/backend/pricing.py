"""Modelflare 实时定价表拉取、分组倍率计算与统计补全工具。"""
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

# (input_price, completion_ratio, cache_ratio, create_cache_ratio, enable_groups)
_FALLBACK_MODELS: dict[str, dict[str, Any]] = {
    "gpt-6.2-sol": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6.1-sol": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6-sol": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6-luna": {"input_price": 0.25, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6.1-terra": {"input_price": 1.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6.2-astra": {"input_price": 8.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6.3-astra": {"input_price": 8.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-6-astra": {"input_price": 10.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-5.6-sol": {"input_price": 5.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-5.6-terra": {"input_price": 2.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "gpt-5.5": {"input_price": 5.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]},
    "claude-opus-5-6": {"input_price": 4.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "claude-sonnet-5-6": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "claude-opus-5-5": {"input_price": 4.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "claude-sonnet-5-5": {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "claude-opus-5": {"input_price": 5.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "claude-haiku-5-5": {"input_price": 0.1, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "claude-haiku-4-5": {"input_price": 1.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]},
    "gemini-3.5-flash-lite": {"input_price": 0.3, "completion_ratio": 8.3333, "cache_ratio": 0.1, "create_cache_ratio": 3.3333, "enable_groups": ["gemini-stable"]},
    "gemini-3.8-flash": {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.7-flash": {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.6-flash": {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.5-flash": {"input_price": 1.5, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]},
    "gemini-3.1-pro-preview": {"input_price": 2.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 2.25, "enable_groups": ["gemini-stable"]},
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
            fetched_models[mname] = {
                "input_price": ip,
                "completion_ratio": cr,
                "cache_ratio": cache_r,
                "create_cache_ratio": cw_r,
                "enable_groups": eg,
            }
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
) -> tuple[str, float]:
    fam = _family_prefix(model_norm)
    prefs_raw = (os.getenv("XUYU_MODELFLARE_GROUP") or "").strip()
    if prefs_raw:
        prefs = [p.strip().lower() for p in prefs_raw.split(",") if p.strip()]
        for pref in prefs:
            if pref in group_ratios:
                if pref in enable_groups or (not enable_groups and pref.startswith(fam + "-")) or pref.startswith(fam + "-"):
                    return pref, group_ratios[pref]
        if len(prefs) == 1 and prefs[0] in group_ratios:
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


def _rates_from_entry(
    model_norm: str,
    entry: dict[str, Any],
    group_ratios: dict[str, float],
) -> tuple[float, float, float, float]:
    ip = float(entry["input_price"])
    cr = float(entry.get("completion_ratio") or 1.0)
    cache_r = float(entry.get("cache_ratio") if entry.get("cache_ratio") is not None else 0.1)
    cw_r = float(entry.get("create_cache_ratio") if entry.get("create_cache_ratio") is not None else 1.25)
    eg = list(entry.get("enable_groups") or [])
    _, ratio = _select_group_ratio(model_norm, eg, group_ratios)
    return (
        ip * ratio,
        ip * cache_r * ratio,
        ip * cw_r * ratio,
        ip * cr * ratio,
    )


def lookup_rates(model: str) -> tuple[float, float, float, float]:
    """返回 Modelflare 折后 (input_per_m, cached_input_per_m, cache_write_per_m, output_per_m) USD。"""
    norm = normalize_model_name(model)
    if not norm:
        return _DEFAULT_RATES

    overrides = _load_env_overrides()
    for key, rates in overrides.items():
        if key and key in norm:
            return rates

    snap = _get_pricing_snapshot()
    models: dict[str, dict[str, Any]] = snap["models"]
    group_ratios: dict[str, float] = snap["group_ratios"]

    entry = models.get(norm)
    if entry is not None:
        return _rates_from_entry(norm, entry, group_ratios)

    # 模糊匹配（如带日期后缀的模型 ID）
    for mkey, ment in models.items():
        if norm.startswith(mkey) or mkey.startswith(norm):
            return _rates_from_entry(norm, ment, group_ratios)

    # 家族兜底按 Modelflare *-stable 倍率折算
    fam = _family_prefix(norm)
    if fam == "openai":
        base = {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["openai-stable"]}
    elif fam == "claude":
        ip = 4.0 if "opus" in norm else (0.1 if "haiku-5" in norm else (1.0 if "haiku" in norm else 2.0))
        base = {"input_price": ip, "completion_ratio": 5.0, "cache_ratio": 0.05, "create_cache_ratio": 1.25, "enable_groups": ["claude-stable"]}
    elif fam == "gemini":
        if "flash-lite" in norm:
            base = {"input_price": 0.3, "completion_ratio": 8.3333, "cache_ratio": 0.1, "create_cache_ratio": 3.3333, "enable_groups": ["gemini-stable"]}
        elif "flash" in norm:
            base = {"input_price": 1.5, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 0.6667, "enable_groups": ["gemini-stable"]}
        else:
            base = {"input_price": 2.0, "completion_ratio": 6.0, "cache_ratio": 0.1, "create_cache_ratio": 2.25, "enable_groups": ["gemini-stable"]}
    else:
        base = {"input_price": 2.0, "completion_ratio": 5.0, "cache_ratio": 0.1, "create_cache_ratio": 1.25, "enable_groups": [f"{fam}-stable"]}
    return _rates_from_entry(norm, base, group_ratios)


def estimate_cost_usd(
    model: str,
    *,
    input_tokens: int = 0,
    cached_input_tokens: int = 0,
    cache_write_tokens: int = 0,
    output_tokens: int = 0,
    cached_included_in_input: bool = True,
) -> float:
    """按 Modelflare 折后单价估算 API 调用金额（USD，保留 6 位小数）。"""
    in_tok = max(0, int(input_tokens or 0))
    cached_tok = max(0, int(cached_input_tokens or 0))
    cw_tok = max(0, int(cache_write_tokens or 0))
    out_tok = max(0, int(output_tokens or 0))
    if in_tok == 0 and cached_tok == 0 and cw_tok == 0 and out_tok == 0:
        return 0.0

    in_r, cached_r, cw_r, out_r = lookup_rates(model)
    non_cached = max(0, in_tok - cached_tok) if cached_included_in_input else in_tok
    cost = (
        non_cached * in_r
        + cached_tok * cached_r
        + cw_tok * cw_r
        + out_tok * out_r
    ) / 1_000_000.0
    return round(cost, 6)


def enrich_stats_with_cost(stats: dict[str, Any] | None, fallback_model: str = "") -> dict[str, Any] | None:
    """为含 token 用量的 stats 字典按 Modelflare 定价补齐/刷新费用；无 token 的旧记录保留原值。"""
    if not isinstance(stats, dict) or not stats:
        return stats
    out = dict(stats)
    model = str(out.get("model") or fallback_model or "").strip()
    existing = float(out.get("cost_usd") or 0.0)
    in_tok = int(out.get("input_tokens") or 0)
    cached_tok = int(out.get("cached_input_tokens") or 0)
    out_tok = int(out.get("output_tokens") or 0)
    has_tokens = (in_tok > 0 or cached_tok > 0 or out_tok > 0)

    if has_tokens and (existing <= 0.0 or (is_modelflare_upstream() and out.get("pricing_provider") != "modelflare")):
        est = estimate_cost_usd(
            model,
            input_tokens=in_tok,
            cached_input_tokens=cached_tok,
            output_tokens=out_tok,
            cached_included_in_input=True,
        )
        if est > 0.0:
            out["cost_usd"] = est
            out["cost_estimated"] = True
            out["pricing_provider"] = "modelflare"
    elif existing > 0.0:
        out["cost_usd"] = round(existing, 6)
    return out
