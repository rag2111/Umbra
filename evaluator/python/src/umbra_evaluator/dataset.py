"""Dataset loading and expected-answer rendering (SPEC §3.5)."""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from .canonical import compact

EXPECTED_TYPES = ("text", "json_schema", "label", "tool_call", "refusal", "sql")


def load_dataset(path: Path) -> dict[str, dict]:
    cases: dict[str, dict] = {}
    for line in path.read_text(encoding="utf-8").lstrip("\ufeff").splitlines():
        line = line.strip()
        if not line:
            continue
        c = json.loads(line)
        if isinstance(c, dict) and c.get("id"):
            cases[str(c["id"])] = c
    return cases


def expected_text(expected: dict | None) -> str | None:
    """Expected answer rendered as plain text (SPEC §3.5)."""
    if not expected:
        return None
    t = expected.get("type")
    if t == "json_schema":
        ans = expected.get("answer")
        return compact(ans) if ans is not None else None
    if t == "label":
        return str(expected.get("label") or "")
    if t == "tool_call":
        return f"TOOL CALL {expected.get('name')}({compact(expected.get('arguments') or {})})"
    ans = expected.get("answer")
    if ans is None:
        return None
    return ans if isinstance(ans, str) else compact(ans)


def expected_summary(expected: dict | None) -> str | None:
    if not expected:
        return None
    t = expected.get("type")
    body = expected_text(expected) or ""
    if t == "refusal":
        return "[refusal] " + body
    if t == "label":
        return "[label] " + body
    if t == "json_schema":
        return "[json_schema] " + body
    if t == "sql":
        return "[sql] " + body
    if t == "tool_call":
        return body
    return body


def request_from_case(case: dict) -> dict:
    req: dict[str, Any] = {"messages": case.get("messages") or []}
    for k in ("tools", "response_format", "max_tokens"):
        if case.get(k) is not None:
            req[k] = case[k]
    return req
