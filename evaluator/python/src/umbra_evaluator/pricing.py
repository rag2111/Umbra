"""Cost model (SPEC §8.4)."""
from __future__ import annotations

HOURS_PER_MONTH = 730.0


def is_fixed(pricing: dict | None) -> bool:
    return float((pricing or {}).get("per_hour", 0) or 0) > 0


def is_priced(pricing: dict | None) -> bool:
    p = pricing or {}
    if is_fixed(p):
        return True
    return float(p.get("input_per_1m", 0) or 0) > 0 or float(p.get("output_per_1m", 0) or 0) > 0


def call_cost(pricing: dict | None, prompt_tokens: int | None, cached_tokens: int, completion_tokens: int | None,
              monthly_requests: float) -> float | None:
    """Cost of one successful call in the report currency, or None when unpriced / no usage."""
    p = pricing or {}
    if not is_priced(p):
        return None
    if is_fixed(p):
        if monthly_requests <= 0:
            return None
        return float(p["per_hour"]) * HOURS_PER_MONTH / float(monthly_requests)
    if prompt_tokens is None and completion_tokens is None:
        return None
    pin = float(p.get("input_per_1m", 0) or 0)
    pout = float(p.get("output_per_1m", 0) or 0)
    pc = p.get("cached_input_per_1m")
    pcached = float(pc) if pc is not None else pin
    prompt = int(prompt_tokens or 0)
    cached = min(max(0, int(cached_tokens or 0)), prompt)
    uncached = prompt - cached
    out = int(completion_tokens or 0)
    return (uncached * pin + cached * pcached + out * pout) / 1000000.0
