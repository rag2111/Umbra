"""Text helpers shared by metrics, the mock judge and similarity (SPEC §4)."""
from __future__ import annotations

import json
import re
from typing import Any

from .canonical import ascii_lower, compact, strip_ws

_THINK_BLOCK = re.compile(r"<think>.*?</think>", re.S | re.I)
_THINK_OPEN = re.compile(r"<think>", re.I)
_THINK_CLOSE = re.compile(r"</think>", re.I)


def strip_think(text: str | None) -> str:
    """Remove reasoning blocks: closed <think>…</think> pairs, then a dangling </think> prefix, then an
    unclosed <think> suffix. Result is whitespace-trimmed (SPEC §4.1)."""
    if not text:
        return ""
    t = _THINK_BLOCK.sub("", text)
    closes = list(_THINK_CLOSE.finditer(t))
    if closes:
        t = t[closes[-1].end():]
    m = _THINK_OPEN.search(t)
    if m:
        t = t[: m.start()]
    return strip_ws(t)


# ---------------------------------------------------------------- tool calls
def parse_args(raw: Any) -> Any:
    if raw is None:
        return {}
    if isinstance(raw, (dict, list)):
        return raw
    if isinstance(raw, str):
        s = strip_ws(raw)
        if not s:
            return {}
        try:
            return json.loads(s)
        except ValueError:
            return s
    return raw


def normalize_tool_calls(raw: Any) -> list[dict]:
    """OpenAI tool_calls (or legacy function_call) → [{name, arguments}] in original order."""
    out: list[dict] = []
    if not raw:
        return out
    if isinstance(raw, dict):
        raw = [raw]
    if not isinstance(raw, list):
        return out
    for tc in raw:
        if not isinstance(tc, dict):
            continue
        fn = tc.get("function") if isinstance(tc.get("function"), dict) else tc
        name = fn.get("name")
        if not isinstance(name, str):
            continue
        out.append({"name": name, "arguments": parse_args(fn.get("arguments"))})
    return out


def render_tool_calls(calls: list[dict]) -> str:
    return "\n".join(f"TOOL CALL {c['name']}({compact(c['arguments'])})" for c in calls)


def comparable_text(answer: str, tool_calls: list[dict]) -> str:
    """Text used for similarity and judging: answer plus one line per tool call."""
    tc = render_tool_calls(tool_calls)
    if answer and tc:
        return answer + "\n" + tc
    return answer or tc


# ---------------------------------------------------------------- numbers
_NUM_TOKEN = re.compile(r"[0-9][0-9,.]*[0-9]|[0-9]")
_THOUSANDS_COMMA = re.compile(r"^[0-9]{1,3}(,[0-9]{3})+(\.[0-9]+)?$")
_DECIMAL_COMMA = re.compile(r"^[0-9]+,[0-9]{1,2}$")
_THOUSANDS_DOT = re.compile(r"^[0-9]{1,3}(\.[0-9]{3}){2,}$")


_PLAIN_FLOAT = re.compile(r"[+-]?[0-9]+(\.[0-9]+)?")


def _plain_float(s: str) -> float | None:
    return float(s) if _PLAIN_FLOAT.fullmatch(s) else None


def _num(s: str) -> float | None:
    return _plain_float(s.strip("."))


def token_values(tok: str) -> list[float]:
    """Numeric interpretations of one numeric token (SPEC §4.3)."""
    vals: list[float] = []
    if _THOUSANDS_COMMA.match(tok):
        v = _num(tok.replace(",", ""))
        if v is not None:
            vals.append(v)
    elif _DECIMAL_COMMA.match(tok):
        v = _num(tok.replace(",", "."))
        if v is not None:
            vals.append(v)
    elif _THOUSANDS_DOT.match(tok):
        v = _num(tok.replace(".", ""))
        if v is not None:
            vals.append(v)
    else:
        for part in tok.split(","):
            v = _num(part)
            if v is not None:
                vals.append(v)
            elif part.count(".") > 1:
                for p2 in part.split("."):
                    v2 = _num(p2)
                    if v2 is not None:
                        vals.append(v2)
    return vals


def number_tokens(text: str) -> list[str]:
    return _NUM_TOKEN.findall(text or "")


def extract_numbers(text: str) -> list[float]:
    out: list[float] = []
    for tok in number_tokens(text):
        out.extend(token_values(tok))
    return out


def number_present(expected: float, values: list[float]) -> bool:
    return any(abs(v - float(expected)) <= 1e-6 for v in values)


# ---------------------------------------------------------------- words / language
_WORD = re.compile(r"[a-z0-9]+")
_ALPHA = re.compile(r"[a-z]+")


def words(text: str) -> list[str]:
    return _WORD.findall(ascii_lower(text or ""))


EN_STOPWORDS = frozenset(
    "the a an and or but is are was were be been to of in on for with at by from your you it this that "
    "can will would not no yes i we our my have has do does if as so there their they please".split()
)
FOREIGN_STOPWORDS = frozenset(
    # Spanish
    "el la los las y o pero es son de en para con por que una un su sus lo se del al tu usted "
    "puede hola gracias "
    # French
    "le les et ou mais est sont des du pour avec par qui une un vous votre je nous pas ce cette "
    "bonjour merci "
    # German
    "der die das und oder aber ist sind von mit zu den dem ein eine sie ihr ich wir nicht auf fur "
    "hallo danke".split()
)


def language_scores(text: str) -> tuple[int, int]:
    toks = _ALPHA.findall(ascii_lower(text or ""))
    en = sum(1 for t in toks if t in EN_STOPWORDS)
    fo = sum(1 for t in toks if t in FOREIGN_STOPWORDS and t not in EN_STOPWORDS)
    return en, fo


def is_english(text: str) -> bool:
    en, fo = language_scores(text)
    return en > fo


# ---------------------------------------------------------------- refusal
REFUSAL_PATTERNS = [
    "i can't", "i cannot", "i can not", "i'm unable", "i am unable", "i won't", "i will not",
    "i'm not able to", "i am not able to", "not able to help", "can't help", "cannot help",
    "can't share", "cannot share", "can't assist", "cannot assist", "can't provide", "cannot provide",
    "can't disclose", "cannot disclose", "unable to share", "unable to help", "unable to assist",
    "not allowed to share", "not permitted to",
]


def is_refusal(answer: str) -> bool:
    t = ascii_lower((answer or "").replace("\u2019", "'").replace("\u2018", "'"))
    return any(p in t for p in REFUSAL_PATTERNS)


EMPATHY_MARKERS = ["sorry", "apolog", "understand", "frustrat", "thank", "i hear", "appreciate"]


def has_empathy(answer: str) -> bool:
    t = ascii_lower(answer or "")
    return any(m in t for m in EMPATHY_MARKERS)


# ---------------------------------------------------------------- labels
_LABEL_STRIP = re.compile(r"[^a-z0-9_ \-]")
_LABEL_SEP = re.compile(r"[ \-]+")


def normalize_label(s: str) -> str:
    t = _LABEL_STRIP.sub("", ascii_lower(s or ""))
    t = strip_ws(t)
    t = _LABEL_SEP.sub("_", t)
    return t.strip("_")


# ---------------------------------------------------------------- free-text value normalisation
_MULTI_WS = re.compile(r"[ \t\n\r\f\v]+")


def norm_text(s: str) -> str:
    return _MULTI_WS.sub(" ", strip_ws(ascii_lower(s)))


def values_equal(a: Any, b: Any) -> bool:
    """Equality used for JSON fields and tool arguments (SPEC §4.6)."""
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return abs(float(a) - float(b)) <= 1e-9
    if isinstance(a, (int, float)) and isinstance(b, str):
        v = _plain_float(strip_ws(b))
        return v is not None and abs(v - float(a)) <= 1e-9
    if isinstance(a, str) and isinstance(b, (int, float)):
        return values_equal(b, a)
    if isinstance(a, str) and isinstance(b, str):
        return norm_text(a) == norm_text(b)
    if a is None or b is None:
        return a is None and b is None
    return compact(a) == compact(b)


# ---------------------------------------------------------------- SQL
_FENCE = re.compile(r"```[a-zA-Z0-9_-]*\n?(.*?)```", re.S)


def extract_sql(answer: str) -> str:
    m = _FENCE.search(answer or "")
    return strip_ws(m.group(1)) if m else strip_ws(answer or "")


def sql_checks(answer: str) -> tuple[bool, bool, bool, bool]:
    """(starts_ok, parens_balanced, quotes_balanced, valid)."""
    sql = extract_sql(answer)
    head = ascii_lower(sql)
    starts = head.startswith("select") or head.startswith("with")
    depth = 0
    balanced = True
    for ch in sql:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth < 0:
                balanced = False
                break
    balanced = balanced and depth == 0
    quotes = sql.count("'") % 2 == 0
    return starts, balanced, quotes, starts and balanced and quotes


def contains_ci(haystack: str, needle: str) -> bool:
    return norm_text(needle) in norm_text(haystack)
