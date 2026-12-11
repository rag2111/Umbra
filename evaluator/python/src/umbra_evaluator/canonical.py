"""Canonical number formatting, rounding and JSON writing (SPEC §2).

Everything that ends up in results.json goes through this module so that the Python and the .NET
evaluators produce byte-identical files.
"""
from __future__ import annotations

import math
from decimal import ROUND_HALF_UP, Decimal
from typing import Any

WS = " \t\n\r\f\v"

# Decimal places per value family (SPEC §2.2).
DP_SCORE = 4      # scores, ratios, rates, similarity, quality index, percentages as fractions
DP_MS = 1         # latencies in milliseconds
DP_TOKENS = 2     # mean token counts, tokens per second
DP_COST = 8       # cost of one call / cost per request
DP_COST_1K = 6    # cost per 1,000 requests, cost per quality point
DP_MONEY = 2      # projected monthly cost


def rnd(value: float | int | None, places: int) -> float | int | None:
    """Round half away from zero on the shortest round-trip decimal representation of ``value``."""
    if value is None:
        return None
    if isinstance(value, bool):
        return value
    if isinstance(value, int):
        return value
    if math.isnan(value) or math.isinf(value):
        return None
    d = Decimal(repr(float(value)))
    q = d.quantize(Decimal(1).scaleb(-places), rounding=ROUND_HALF_UP)
    f = float(q)
    if f == 0.0:
        f = 0.0
    return f


def r4(v):
    return rnd(v, DP_SCORE)


def fmt_num(value: float | int) -> str:
    """Plain decimal notation, no exponent, trailing zeros removed, integral values without '.0'."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if math.isnan(value) or math.isinf(value):
        return "null"
    if value == 0:
        return "0"
    d = Decimal(repr(float(value)))
    s = format(d, "f")
    if "." in s:
        s = s.rstrip("0").rstrip(".")
    if s in ("-0", ""):
        s = "0"
    return s


_ESC = {'"': '\\"', "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\b": "\\b", "\f": "\\f"}


def json_str(s: str) -> str:
    out = ['"']
    for ch in s:
        e = _ESC.get(ch)
        if e is not None:
            out.append(e)
        elif ord(ch) < 0x20:
            out.append("\\u%04x" % ord(ch))
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def _key_sort(keys):
    return sorted(keys)  # Python str ordering == Unicode code point order


def dumps(obj: Any, indent: int | None = 2) -> str:
    """Canonical JSON: sorted keys, 2-space indent (or compact when indent is None), SPEC §2.3."""
    parts: list[str] = []
    _write(obj, parts, indent, 0)
    return "".join(parts)


def _write(obj, parts, indent, level):
    if obj is None:
        parts.append("null")
    elif obj is True:
        parts.append("true")
    elif obj is False:
        parts.append("false")
    elif isinstance(obj, (int, float)):
        parts.append(fmt_num(obj))
    elif isinstance(obj, str):
        parts.append(json_str(obj))
    elif isinstance(obj, dict):
        if not obj:
            parts.append("{}")
            return
        keys = _key_sort(obj.keys())
        if indent is None:
            parts.append("{")
            for i, k in enumerate(keys):
                if i:
                    parts.append(",")
                parts.append(json_str(str(k)))
                parts.append(":")
                _write(obj[k], parts, indent, level + 1)
            parts.append("}")
        else:
            pad = " " * (indent * (level + 1))
            parts.append("{\n")
            for i, k in enumerate(keys):
                if i:
                    parts.append(",\n")
                parts.append(pad)
                parts.append(json_str(str(k)))
                parts.append(": ")
                _write(obj[k], parts, indent, level + 1)
            parts.append("\n" + " " * (indent * level) + "}")
    elif isinstance(obj, (list, tuple)):
        if not obj:
            parts.append("[]")
            return
        if indent is None:
            parts.append("[")
            for i, v in enumerate(obj):
                if i:
                    parts.append(",")
                _write(v, parts, indent, level + 1)
            parts.append("]")
        else:
            pad = " " * (indent * (level + 1))
            parts.append("[\n")
            for i, v in enumerate(obj):
                if i:
                    parts.append(",\n")
                parts.append(pad)
                _write(v, parts, indent, level + 1)
            parts.append("\n" + " " * (indent * level) + "]")
    else:
        raise TypeError(f"not JSON serialisable: {type(obj).__name__}")


def compact(obj: Any) -> str:
    """Compact canonical JSON (sorted keys, no whitespace) used for hashing and display."""
    return dumps(obj, indent=None)


def ascii_lower(s: str) -> str:
    return s.translate(_LOWER)


_LOWER = {c: c + 32 for c in range(ord("A"), ord("Z") + 1)}


def strip_ws(s: str) -> str:
    return s.strip(WS)


def truncate(s: str | None, limit: int) -> str | None:
    if s is None:
        return None
    if len(s) <= limit:
        return s
    return s[:limit] + "…[truncated]"
