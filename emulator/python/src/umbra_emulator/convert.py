"""Convert a CSV (prompt[,expected][,category][,system]) or an OpenAI chat-log JSONL into UMBRA dataset JSONL."""
from __future__ import annotations

import csv
import io
import json
from pathlib import Path

COLUMNS = ["prompt", "expected", "category", "system"]


def _case(idx: int, messages: list[dict], expected: str | None, category: str | None, extra: dict | None = None) -> dict:
    case: dict = {"id": f"case-{idx:04d}", "category": category or "general", "difficulty": "medium",
                  "messages": messages}
    if expected:
        case["expected"] = {"type": "text", "answer": expected}
    for k, v in (extra or {}).items():
        if v is not None:
            case[k] = v
    return case


def from_csv(text: str) -> list[dict]:
    rows = list(csv.reader(io.StringIO(text.lstrip("\ufeff"))))
    if not rows:
        return []
    head = [h.strip().lower() for h in rows[0]]
    if "prompt" in head:
        idx = {c: head.index(c) for c in COLUMNS if c in head}
        body = rows[1:]
    else:
        idx = {c: i for i, c in enumerate(COLUMNS)}
        body = rows
    out = []
    for r in body:
        def col(name):
            i = idx.get(name)
            return r[i].strip() if i is not None and i < len(r) and r[i].strip() else None
        prompt = col("prompt")
        if prompt is None:
            continue
        msgs = []
        if col("system"):
            msgs.append({"role": "system", "content": col("system")})
        msgs.append({"role": "user", "content": prompt})
        out.append(_case(len(out) + 1, msgs, col("expected"), col("category")))
    return out


def from_jsonl(text: str) -> list[dict]:
    out = []
    for line in text.lstrip("\ufeff").splitlines():
        line = line.strip()
        if not line:
            continue
        o = json.loads(line)
        msgs = list(o.get("messages") or [])
        if not msgs:
            continue
        expected = o.get("expected")
        if isinstance(expected, dict):
            exp_text = None
        else:
            exp_text = expected
            expected = None
        if msgs and msgs[-1].get("role") == "assistant":
            last = msgs.pop()
            if exp_text is None and expected is None and isinstance(last.get("content"), str):
                exp_text = last["content"]
        extra = {k: o.get(k) for k in ("tools", "response_format", "max_tokens", "context", "tags")}
        case = _case(len(out) + 1, msgs, exp_text, o.get("category"), extra)
        if isinstance(expected, dict):
            case["expected"] = expected
        if o.get("id"):
            case["id"] = str(o["id"])
        out.append(case)
    return out


def convert(src: Path, dst: Path) -> int:
    text = src.read_text(encoding="utf-8")
    cases = from_csv(text) if src.suffix.lower() == ".csv" else from_jsonl(text)
    dst.parent.mkdir(parents=True, exist_ok=True)
    with dst.open("w", encoding="utf-8", newline="\n") as f:
        for c in cases:
            f.write(json.dumps(c, ensure_ascii=False) + "\n")
    return len(cases)
