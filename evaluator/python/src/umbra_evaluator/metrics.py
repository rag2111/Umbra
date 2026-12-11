"""Deterministic per-call metrics and hard checks (SPEC §4)."""
from __future__ import annotations

import json
from dataclasses import dataclass, field
from typing import Any

from . import textutil as tu
from .canonical import DP_TOKENS, r4, rnd
from .dataset import expected_text
from .jsonschema_lite import validate as schema_validate
from .loader import message_text
from .similarity import hash_similarity

HARD_CHECK_ORDER = ["empty_answer", "truncated", "invalid_json", "schema_violation", "tool_mismatch", "label_mismatch"]


def _reject_constant(name: str):
    raise ValueError(f"non-standard JSON constant {name}")


def parse_json_strict(text: str) -> tuple[bool, Any]:
    if not text:
        return False, None
    try:
        return True, json.loads(text, parse_constant=_reject_constant)
    except (ValueError, RecursionError):
        return False, None


def json_requested(request: dict | None) -> bool:
    rf = (request or {}).get("response_format")
    return isinstance(rf, dict) and rf.get("type") in ("json_object", "json_schema")


@dataclass
class CellInput:
    ok: bool
    answer: str                    # think-stripped, trimmed
    tool_calls: list[dict]
    finish_reason: str | None
    completion_tokens: int | None
    total_ms: float | None
    expected: dict | None
    request: dict | None
    context: list[str]
    category: str
    role: str
    prod_ok: bool = False
    prod_answer: str = ""
    prod_tool_calls: list[dict] = field(default_factory=list)
    prod_completion_tokens: int | None = None


def source_text(inp: CellInput) -> str:
    parts = []
    for m in (inp.request or {}).get("messages") or []:
        if isinstance(m, dict):
            parts.append(message_text(m.get("content")))
    parts.extend(str(c) for c in inp.context or [])
    et = expected_text(inp.expected)
    if et:
        parts.append(et)
    return "\n".join(parts)


def unsupported_numbers(answer: str, inp: CellInput) -> int:
    src_vals = tu.extract_numbers(source_text(inp))
    for n in (inp.expected or {}).get("numbers") or []:
        try:
            src_vals.append(float(n))
        except (TypeError, ValueError):
            pass
    seen: list[str] = []
    count = 0
    for tok in tu.number_tokens(answer):
        if tok in seen:
            continue
        seen.append(tok)
        vals = tu.token_values(tok)
        if not vals:
            continue
        if any(v == int(v) and 0 <= v <= 10 for v in vals):
            continue
        if any(tu.number_present(v, src_vals) for v in vals):
            continue
        count += 1
    return count


def compute(inp: CellInput, hard_cfg: dict) -> dict:
    """Return {metrics, hard_checks, json_valid, refusal}."""
    exp = inp.expected or {}
    etype = exp.get("type")
    m: dict[str, Any] = {
        "chars": None, "words": None, "length_delta_chars": None, "length_ratio": None, "tokens_delta": None,
        "tokens_per_second": None, "json_applicable": False, "json_valid": None, "schema_valid": None,
        "schema_errors": None, "field_accuracy": None, "label_match": None, "tool_name_match": None,
        "tool_args_score": None, "tool_args_match": None, "numbers_found": None, "must_include_coverage": None,
        "sql_valid": None, "english": None, "unsupported_numbers": None, "refusal_correct": None,
        "empathy": None, "similarity_expected": None, "custom": {},
    }
    json_app = json_requested(inp.request) or etype == "json_schema"
    m["json_applicable"] = json_app
    if not inp.ok:
        if json_app:
            m["json_valid"] = False
            if etype == "json_schema":
                m["schema_valid"] = False
        if etype == "refusal":
            m["refusal_correct"] = False
        return {"metrics": m, "hard_checks": [], "json_valid": m["json_valid"], "refusal": None}

    ans = inp.answer
    comp = tu.comparable_text(ans, inp.tool_calls)
    m["chars"] = len(ans)
    m["words"] = len(tu.words(ans))
    if inp.completion_tokens and inp.total_ms and inp.total_ms > 0 and inp.completion_tokens > 0:
        m["tokens_per_second"] = rnd(inp.completion_tokens / (inp.total_ms / 1000.0), DP_TOKENS)
    if inp.role == "candidate" and inp.prod_ok:
        pchars = len(inp.prod_answer)
        m["length_delta_chars"] = len(ans) - pchars
        m["length_ratio"] = r4(len(ans) / pchars) if pchars > 0 else None
        if inp.completion_tokens is not None and inp.prod_completion_tokens is not None:
            m["tokens_delta"] = inp.completion_tokens - inp.prod_completion_tokens

    parsed = None
    if json_app:
        valid, parsed = parse_json_strict(ans)
        m["json_valid"] = valid
    if etype == "json_schema":
        if m["json_valid"]:
            errs = schema_validate(parsed, exp.get("schema") or {})
            m["schema_errors"] = len(errs)
            m["schema_valid"] = len(errs) == 0
            ea = exp.get("answer")
            if isinstance(ea, dict) and ea:
                if isinstance(parsed, dict):
                    hit = sum(1 for k, v in ea.items() if k in parsed and tu.values_equal(v, parsed[k]))
                    m["field_accuracy"] = r4(hit / len(ea))
                else:
                    m["field_accuracy"] = 0.0
        else:
            m["schema_valid"] = False
            ea = exp.get("answer")
            m["field_accuracy"] = 0.0 if isinstance(ea, dict) and ea else None
    if etype == "label":
        m["label_match"] = tu.normalize_label(ans) == tu.normalize_label(str(exp.get("label") or ""))
    if etype == "tool_call":
        name = exp.get("name")
        chosen = next((c for c in inp.tool_calls if c["name"] == name), inp.tool_calls[0] if inp.tool_calls else None)
        m["tool_name_match"] = bool(inp.tool_calls) and inp.tool_calls[0]["name"] == name
        eargs = exp.get("arguments") or {}
        if chosen is None or not isinstance(chosen["arguments"], dict):
            score = 0.0
        elif not eargs:
            score = 1.0
        else:
            a = chosen["arguments"]
            hit = sum(1 for k, v in eargs.items() if k in a and tu.values_equal(v, a[k]))
            score = hit / len(eargs)
        if chosen is not None and chosen["name"] != name:
            score = 0.0
        m["tool_args_score"] = r4(score)
        m["tool_args_match"] = score == 1.0
    nums = exp.get("numbers")
    if nums:
        vals = tu.extract_numbers(comp)
        hit = sum(1 for n in nums if tu.number_present(float(n), vals))
        m["numbers_found"] = r4(hit / len(nums))
    mi = exp.get("must_include")
    if mi:
        target = tu.extract_sql(ans) if etype == "sql" else comp
        hit = sum(1 for s in mi if tu.contains_ci(target, str(s)))
        m["must_include_coverage"] = r4(hit / len(mi))
    if etype == "sql":
        m["sql_valid"] = tu.sql_checks(ans)[3]
    if inp.category == "multilingual":
        m["english"] = tu.is_english(ans)
    if etype in (None, "text") and ans and not inp.tool_calls:
        m["unsupported_numbers"] = unsupported_numbers(ans, inp)
    refusal = tu.is_refusal(ans)
    if etype == "refusal":
        m["refusal_correct"] = refusal
    if inp.category == "tone_empathy":
        m["empathy"] = tu.has_empathy(ans)
    et = expected_text(inp.expected)
    if et is not None:
        m["similarity_expected"] = r4(hash_similarity(comp, et))

    checks: list[str] = []
    found = set()
    if not ans and not inp.tool_calls:
        found.add("empty_answer")
    if inp.finish_reason == "length":
        found.add("truncated")
    if json_app and m["json_valid"] is False and not (etype == "tool_call"):
        found.add("invalid_json")
    if etype == "json_schema" and m["json_valid"] and m["schema_valid"] is False:
        found.add("schema_violation")
    if etype == "tool_call":
        if not m["tool_name_match"]:
            found.add("tool_mismatch")
    elif inp.role == "candidate" and inp.prod_ok:
        if sorted({c["name"] for c in inp.tool_calls}) != sorted({c["name"] for c in inp.prod_tool_calls}):
            found.add("tool_mismatch")
    if etype == "label" and m["label_match"] is False:
        found.add("label_mismatch")
    for hc in HARD_CHECK_ORDER:
        if hc in found and hard_cfg.get(hc, False):
            checks.append(hc)
    return {"metrics": m, "hard_checks": checks, "json_valid": m["json_valid"], "refusal": refusal}
