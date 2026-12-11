"""Statistics helpers (SPEC §8.1). Sums are always accumulated left to right in the given order."""
from __future__ import annotations

import math


def fsum_ordered(values: list[float]) -> float:
    s = 0.0
    for v in values:
        s += v
    return s


def mean(values: list[float]) -> float | None:
    if not values:
        return None
    return fsum_ordered(values) / len(values)


def percentile(values: list[float], p: float) -> float | None:
    """Linear interpolation between closest ranks (same as the reference repository)."""
    if not values:
        return None
    v = sorted(values)
    k = (len(v) - 1) * (p / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return v[int(k)]
    return v[f] + (v[c] - v[f]) * (k - f)


def median(values: list[float]) -> float | None:
    return percentile(values, 50.0)


def ratio(num: int | float, den: int | float) -> float | None:
    if not den:
        return None
    return num / den
