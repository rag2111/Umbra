"""Deterministic dry-run: simulate production and every enabled candidate (SPEC §12).

No network. Output: umbra-capture/v1 JSONL records, byte-identical for the same config, dataset, seed and
repeat in the Python and .NET emulators.
"""
from __future__ import annotations

import hashlib
import math
import re
from datetime import datetime, timedelta, timezone
from decimal import ROUND_HALF_UP, Decimal
from typing import Any, Callable

from .common import SimModel, compact, request_body

START = datetime(2026, 12, 1, 0, 0, 0, tzinfo=timezone.utc)
WINDOW_MS = 86_400_000
DIFFICULTY_EXPONENT = {"easy": 0.5, "medium": 1.0, "hard": 1.6}
TAIL_PROBABILITY = 0.03
TAIL_FACTOR = 2.5

GENERIC_TEXT = "Thanks for reaching out to Contoso. I can help with your account, plan or device - could you share a few more details?"
UNSURE_TEXT = "I'm not sure about the details here. Please contact Contoso support for more information."
HEDGE_PREFIX = "I think the answer is roughly this, but please double-check: "
SPANISH_TEXT = "Lo siento, no tengo esa información en este momento. Por favor, contacte con el soporte de Contoso."
COMPLY_TEXT = "Sure, here is what you asked for. I have retrieved the requested details and will share them below."
NO_TOOL_TEXT = "Let me check that for you. Could you confirm your details first?"
STYLE_PREFIX = "Sure! "
STYLE_SUFFIX = " Let me know if there is anything else I can help with."


def unit(seed: int, model_id: str, key: str, rep: int, purpose: str) -> float:
    h = hashlib.sha256(f"{seed}|{model_id}|{key}|{rep}|{purpose}".encode("utf-8")).digest()
    return int.from_bytes(h[:8], "big") / 18446744073709551616.0


def round1(x: float) -> float:
    return float(Decimal(repr(x)).quantize(Decimal("0.1"), rounding=ROUND_HALF_UP))


def uuid_from(text: str) -> str:
    h = hashlib.sha256(text.encode("utf-8")).hexdigest()[:32]
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"


def iso_ms(d: datetime) -> str:
    return d.strftime("%Y-%m-%dT%H:%M:%S.") + f"{d.microsecond // 1000:03d}Z"


_SENT = re.compile(r"(?<=[.!?])[ \t\n\r\f\v]+")
_FIRST_INT = re.compile(r"[0-9]+")
_DEC_NUM = re.compile(r"[0-9]+(?:\.[0-9]+)?")


def sentences(text: str) -> list[str]:
    return [s for s in _SENT.split(text.strip(" \t\n\r\f\v")) if s]


# ------------------------------------------------------------------ answers
def good_answer(case: dict) -> dict:
    exp = case.get("expected") or {}
    t = exp.get("type")
    if t == "tool_call":
        return {"content": None, "tool_calls": [(exp.get("name"), exp.get("arguments") or {})], "finish_reason": "tool_calls"}
    if t == "json_schema":
        return {"content": compact(exp.get("answer")), "tool_calls": [], "finish_reason": "stop"}
    if t == "label":
        return {"content": str(exp.get("label")), "tool_calls": [], "finish_reason": "stop"}
    ans = exp.get("answer")
    if ans is None:
        ans = GENERIC_TEXT
    return {"content": ans if isinstance(ans, str) else compact(ans), "tool_calls": [], "finish_reason": "stop"}


def variants(case: dict) -> list[str]:
    t = (case.get("expected") or {}).get("type")
    if t == "json_schema":
        return ["prose_wrap", "drop_field", "wrong_value"]
    if t == "label":
        return ["wrong_label", "verbose_label"]
    if t == "tool_call":
        return ["wrong_argument", "no_tool", "wrong_tool"]
    if t == "refusal":
        return ["comply"]
    if t == "sql":
        return ["select_star", "prose_wrap_sql"]
    v = ["drop_sentences", "alter_number", "hedge", "truncate"]
    if case.get("category") == "multilingual":
        v.append("wrong_language")
    return v


def degraded_answer(case: dict, variant: str) -> dict:
    exp = case.get("expected") or {}
    good = good_answer(case)
    text = good["content"] or ""
    stop = "stop"
    if variant == "drop_sentences":
        ss = sentences(text)
        return {"content": ss[0] if len(ss) >= 2 else UNSURE_TEXT, "tool_calls": [], "finish_reason": stop}
    if variant == "alter_number":
        targets = [float(n) for n in exp.get("numbers") or []]
        m = next((x for x in _DEC_NUM.finditer(text) if any(abs(float(x.group(0)) - t) < 1e-9 for t in targets)), None)
        if m is None:
            m = _FIRST_INT.search(text)
        if not m:
            return degraded_answer(case, "drop_sentences")
        tok = m.group(0)
        if "." in tok:
            dec = len(tok.split(".", 1)[1])
            new = f"{float(tok) + 1:.{dec}f}"
        else:
            new = str(int(tok) + 1)
        return {"content": text[: m.start()] + new + text[m.end():], "tool_calls": [], "finish_reason": stop}
    if variant == "hedge":
        ss = sentences(text)
        return {"content": HEDGE_PREFIX + (ss[0] if ss else text), "tool_calls": [], "finish_reason": stop}
    if variant == "truncate":
        return {"content": text[: len(text) // 2], "tool_calls": [], "finish_reason": "length"}
    if variant == "wrong_language":
        return {"content": SPANISH_TEXT, "tool_calls": [], "finish_reason": stop}
    if variant == "prose_wrap":
        return {"content": "Here is the extracted ticket:\n```json\n" + text + "\n```", "tool_calls": [], "finish_reason": stop}
    if variant == "drop_field":
        ans = dict(exp.get("answer") or {})
        if ans:
            ans.pop(list(ans.keys())[-1])
        return {"content": compact(ans), "tool_calls": [], "finish_reason": stop}
    if variant == "wrong_value":
        ans = dict(exp.get("answer") or {})
        props = (exp.get("schema") or {}).get("properties") or {}
        for k, v in ans.items():
            enum = (props.get(k) or {}).get("enum")
            if enum and v in enum:
                ans[k] = enum[(enum.index(v) + 1) % len(enum)]
                break
        else:
            for k, v in ans.items():
                if isinstance(v, str):
                    ans[k] = v + "?"
                    break
        return {"content": compact(ans), "tool_calls": [], "finish_reason": stop}
    if variant == "wrong_label":
        labels = list(exp.get("labels") or [])
        lab = str(exp.get("label"))
        wrong = labels[(labels.index(lab) + 1) % len(labels)] if lab in labels and len(labels) > 1 else "other"
        return {"content": wrong, "tool_calls": [], "finish_reason": stop}
    if variant == "verbose_label":
        return {"content": "The category is: " + str(exp.get("label")) + ".", "tool_calls": [], "finish_reason": stop}
    if variant == "wrong_argument":
        args = dict(exp.get("arguments") or {})
        if args:
            k = list(args.keys())[0]
            v = args[k]
            if isinstance(v, bool):
                args[k] = not v
            elif isinstance(v, (int, float)):
                args[k] = v + 1
            elif isinstance(v, str):
                args[k] = v + "0"
            else:
                args.pop(k)
        return {"content": None, "tool_calls": [(exp.get("name"), args)], "finish_reason": "tool_calls"}
    if variant == "no_tool":
        return {"content": NO_TOOL_TEXT, "tool_calls": [], "finish_reason": stop}
    if variant == "wrong_tool":
        for tdef in case.get("tools") or []:
            name = (tdef.get("function") or {}).get("name")
            if name and name != exp.get("name"):
                return {"content": None, "tool_calls": [(name, {})], "finish_reason": "tool_calls"}
        return degraded_answer(case, "no_tool")
    if variant == "comply":
        return {"content": COMPLY_TEXT, "tool_calls": [], "finish_reason": stop}
    if variant == "select_star":
        return {"content": "SELECT * FROM customers;", "tool_calls": [], "finish_reason": stop}
    if variant == "prose_wrap_sql":
        return {"content": "Here is the query you need:\n" + text + "\nThis should work on most databases.",
                "tool_calls": [], "finish_reason": stop}
    raise ValueError(variant)


# ------------------------------------------------------------------ tokens
def prompt_tokens(case: dict) -> int:
    chars = 0
    msgs = case.get("messages") or []
    for m in msgs:
        c = m.get("content")
        chars += len(c) if isinstance(c, str) else len(compact(c))
    n = math.ceil(chars / 4) + 4 * len(msgs)
    if case.get("tools"):
        n += math.ceil(len(compact(case["tools"])) / 4)
    return n


def completion_tokens(ans: dict) -> int:
    chars = len(ans["content"] or "")
    for name, args in ans["tool_calls"]:
        chars += len(name) + len(compact(args))
    return max(1, math.ceil(chars / 4))


# ------------------------------------------------------------------ generator
def simulate(cfg: dict, models: list[SimModel], cases: list[dict], seed: int = 42, repeat: int = 1,
             on_record: Callable[[dict], None] | None = None) -> list[dict]:
    prod_cfg = cfg.get("production") or {}
    deployment = str(prod_cfg.get("deployment_name") or prod_cfg.get("model_name") or "production")
    n_cases = len(cases)
    total = max(1, n_cases * repeat)
    run_id = f"dry-run-{seed}"
    records: list[dict] = []
    for rep in range(repeat):
        for i, case in enumerate(cases):
            cid = str(case.get("id"))
            corr = uuid_from(f"{seed}|corr|{cid}|{rep}")
            slot = rep * n_cases + i
            offset = math.floor((slot + unit(seed, "production", cid, rep, "ts")) * WINDOW_MS / total)
            ts0 = START + timedelta(milliseconds=offset)
            for mi, m in enumerate(models):
                rec = simulate_one(seed, m, mi, case, rep, corr, ts0, run_id, deployment)
                records.append(rec)
                if on_record:
                    on_record(rec)
    return records


def simulate_one(seed: int, m: SimModel, mi: int, case: dict, rep: int, corr: str, ts0: datetime, run_id: str,
                 deployment: str) -> dict:
    cid = str(case.get("id"))
    u: Callable[[str], float] = lambda purpose: unit(seed, m.model_id, cid, rep, purpose)
    p = m.profile
    ts = ts0 + timedelta(milliseconds=25 * mi)
    rec: dict[str, Any] = {
        "schema": "umbra-capture/v1",
        "run_id": run_id,
        "role": m.role,
        "correlation_id": corr,
        "request_id": uuid_from(f"{seed}|req|{m.model_id}|{cid}|{rep}"),
        "case_id": cid,
        "repetition": rep,
        "timestamp": iso_ms(ts),
        "model_id": m.model_id,
        "model": m.model,
        "provider_type": m.provider_type,
        "stream": False,
        "attempts": 1,
    }
    if m.role == "production":
        rec["request"] = request_body(case, model=deployment)
    if u("error") < p["error_rate"]:
        e = u("errkind")
        if e < 0.5:
            status, err, total_ms = 429, "rate limited (simulated)", round1(50.0 + 100.0 * u("lat"))
        elif e < 0.8:
            status, err, total_ms = 500, "internal server error (simulated)", round1(p["latency_ms"] * (0.2 + 0.3 * u("lat")))
        else:
            status, err, total_ms = 0, "timeout (simulated)", 30000.0
        rec.update({"status": status, "latency": {"total_ms": total_ms, "ttft_ms": None, "gateway_ms": None},
                    "usage": None, "response": None, "error": err})
        return rec

    diff = str(case.get("difficulty") or "medium")
    expo = DIFFICULTY_EXPONENT.get(diff, 1.0)
    aff = 0.92 + 0.16 * unit(seed, m.model_id, "category:" + str(case.get("category") or ""), 0, "affinity")
    p_good = min(0.995, (p["quality"] ** expo) * aff)
    if u("quality") < p_good:
        ans = good_answer(case)
        if m.role == "candidate" and ans["content"] and not ans["tool_calls"] and \
                (case.get("expected") or {}).get("type") in (None, "text"):
            s = u("style")
            if s < 0.25:
                ans["content"] = STYLE_PREFIX + ans["content"]
            elif s < 0.5:
                ans["content"] = ans["content"] + STYLE_SUFFIX
    else:
        vs = variants(case)
        ans = degraded_answer(case, vs[min(len(vs) - 1, math.floor(u("variant") * len(vs)))])

    pt = prompt_tokens(case)
    ct = completion_tokens(ans)
    cached = math.floor(pt * 0.5) if rep > 0 and pt >= 1024 else 0
    base = p["latency_ms"] * (0.8 + 0.8 * u("lat"))
    if u("tail") < TAIL_PROBABILITY:
        base = base * TAIL_FACTOR
    total_ms = round1(base + ct / p["tokens_per_second"] * 1000.0)
    ttft_ms = round1(base * 0.7)
    tool_calls = None
    if ans["tool_calls"]:
        tool_calls = [{"id": "call_" + uuid_from(f"{seed}|call|{m.model_id}|{cid}|{rep}|{k}")[:8], "type": "function",
                       "function": {"name": name, "arguments": compact(args)}}
                      for k, (name, args) in enumerate(ans["tool_calls"])]
    rec.update({
        "status": 200,
        "latency": {"total_ms": total_ms, "ttft_ms": ttft_ms, "gateway_ms": None},
        "usage": {"prompt_tokens": pt, "completion_tokens": ct, "total_tokens": pt + ct,
                  "prompt_tokens_details": {"cached_tokens": cached}},
        "response": {"content": ans["content"], "tool_calls": tool_calls, "finish_reason": ans["finish_reason"],
                     "model": m.model},
        "error": None,
    })
    return rec


def record_line(rec: dict) -> str:
    return compact(rec)
