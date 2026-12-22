"""模型 API 计费单价估算与统计补全工具。"""
from __future__ import annotations

import json
import os
from typing import Any

USD_TO_CNY = float(os.getenv("XUYU_USD_TO_CNY") or "7.25")

# (input_per_1m, cached_input_per_1m, cache_write_per_1m, output_per_1m) in USD
_DEFAULT_RATES: tuple[float, float, float, float] = (1.25, 0.125, 1.25, 10.00)

_ENV_OVERRIDES: dict[str, tuple[float, float, float, float]] | None = None


def _load_env_overrides() -> dict[str, tuple[float, float, float, float]]:
    global _ENV_OVERRIDES
    if _ENV_OVERRIDES is not None:
        return _ENV_OVERRIDES
    parsed: dict[str, tuple[float, float, float, float]] = {}
    raw = (os.getenv("XUYU_MODEL_PRICES_JSON") or "").strip()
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
    _ENV_OVERRIDES = parsed
    return parsed


def normalize_model_name(model: str) -> str:
    s = (model or "").strip()
    for pfx in ("openai-agent/", "codex-sdk/", "claude-agent/", "gemini/", "anthropic/", "responses/"):
        if s.lower().startswith(pfx):
            s = s[len(pfx):]
            break
    return s.strip().lower()


def lookup_rates(model: str) -> tuple[float, float, float, float]:
    """返回 (input_per_m, cached_input_per_m, cache_write_per_m, output_per_m) USD。"""
    norm = normalize_model_name(model)
    if not norm:
        return _DEFAULT_RATES

    overrides = _load_env_overrides()
    for key, rates in overrides.items():
        if key and key in norm:
            return rates

    if norm.startswith("gpt-5") or norm.startswith("gpt-6"):
        if "pro" in norm:
            return (15.0, 1.50, 15.0, 120.0)
        if "nano" in norm:
            return (0.05, 0.005, 0.05, 0.40)
        if "mini" in norm:
            return (0.25, 0.025, 0.25, 2.00)
        return (1.25, 0.125, 1.25, 10.00)

    if "gpt-4.1-nano" in norm:
        return (0.10, 0.025, 0.10, 0.40)
    if "gpt-4.1-mini" in norm:
        return (0.40, 0.10, 0.40, 1.60)
    if "gpt-4.1" in norm:
        return (2.00, 0.50, 2.00, 8.00)
    if "gpt-4o-mini" in norm:
        return (0.15, 0.075, 0.15, 0.60)
    if "gpt-4o" in norm:
        return (2.50, 1.25, 2.50, 10.00)

    if "o4-mini" in norm or "o3-mini" in norm or "o1-mini" in norm:
        return (1.10, 0.275, 1.10, 4.40)
    if norm.startswith("o3") or norm.startswith("o1"):
        return (2.00, 0.50, 2.00, 8.00)

    if "claude-opus-4-1" in norm or "claude-opus-4-0" in norm:
        return (15.0, 1.50, 18.75, 75.0)
    if "claude-opus" in norm:
        return (5.00, 0.50, 6.25, 25.00)
    if "claude-sonnet" in norm:
        return (3.00, 0.30, 3.75, 15.00)
    if "claude-haiku" in norm:
        return (1.00, 0.10, 1.25, 5.00)

    if "gemini" in norm:
        if "flash-lite" in norm:
            return (0.10, 0.025, 0.10, 0.40)
        if "flash" in norm:
            return (0.30, 0.075, 0.30, 2.50)
        if "pro" in norm:
            return (1.25, 0.3125, 1.25, 10.00)

    if "deepseek" in norm:
        return (0.28, 0.028, 0.28, 0.42)

    return _DEFAULT_RATES


def estimate_cost_usd(
    model: str,
    *,
    input_tokens: int = 0,
    cached_input_tokens: int = 0,
    cache_write_tokens: int = 0,
    output_tokens: int = 0,
    cached_included_in_input: bool = True,
) -> float:
    """按 token 用量估算 API 调用金额（USD，保留 6 位小数）。"""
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
    """为缺少 cost_usd 但含 token 用量的 stats 字典自动补齐估算费用。"""
    if not isinstance(stats, dict) or not stats:
        return stats
    out = dict(stats)
    model = str(out.get("model") or fallback_model or "").strip()
    existing = float(out.get("cost_usd") or 0.0)
    in_tok = int(out.get("input_tokens") or 0)
    cached_tok = int(out.get("cached_input_tokens") or 0)
    out_tok = int(out.get("output_tokens") or 0)

    if existing <= 0.0 and (in_tok > 0 or cached_tok > 0 or out_tok > 0):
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
    elif existing > 0.0:
        out["cost_usd"] = round(existing, 6)
    return out
