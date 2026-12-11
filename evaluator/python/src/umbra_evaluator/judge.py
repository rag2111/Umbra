"""LLM-as-judge: prompt rendering, providers (foundry / azure / openai / mock), retries and cache (SPEC §6–7)."""
from __future__ import annotations

import hashlib
import json
import os
import random
import subprocess
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from . import textutil as tu
from .canonical import fmt_num, rnd
from .config import Rubric
from .dataset import expected_text
from .loader import message_text
from .metrics import CellInput

COGNITIVE_SCOPE = "https://cognitiveservices.azure.com"
TOKEN_TTL_SECONDS = 45 * 60


# =================================================================== prompt rendering
def truncate_middle(text: str, limit: int) -> str:
    if limit <= 0 or len(text) <= limit:
        return text
    half = limit // 2
    removed = len(text) - 2 * half
    return text[:half] + f"\n…[{removed} chars truncated]…\n" + text[len(text) - half:]


def render_conversation(request: dict | None, limit: int) -> str:
    parts = []
    for m in (request or {}).get("messages") or []:
        if not isinstance(m, dict):
            continue
        role = str(m.get("role") or "user")
        text = message_text(m.get("content"))
        tcs = tu.normalize_tool_calls(m.get("tool_calls"))
        if tcs:
            text = (text + "\n" if text else "") + tu.render_tool_calls(tcs)
        parts.append(f"[{role}]: {text}")
    return truncate_middle("\n\n".join(parts), limit)


def render_format(request: dict | None, expected: dict | None) -> str:
    lines = []
    rf = (request or {}).get("response_format")
    if isinstance(rf, dict) and rf.get("type"):
        lines.append(f"response_format: {rf.get('type')}")
        js = rf.get("json_schema")
        if isinstance(js, dict) and js.get("schema"):
            lines.append("schema: " + tu.compact(js["schema"]))
    tools = (request or {}).get("tools")
    if tools:
        names = [((t.get("function") or {}).get("name") or t.get("name")) for t in tools if isinstance(t, dict)]
        lines.append("tools available: " + ", ".join(str(n) for n in names if n))
    if expected and expected.get("type") == "json_schema" and expected.get("schema"):
        lines.append("expected JSON schema: " + tu.compact(expected["schema"]))
    if expected and expected.get("type") == "label" and expected.get("labels"):
        lines.append("allowed labels: " + ", ".join(str(x) for x in expected["labels"]))
    return "## REQUESTED OUTPUT FORMAT\n" + "\n".join(lines) + "\n\n" if lines else ""


def render_criteria(rubric: Rubric, weights: dict[str, float]) -> str:
    out = []
    for c in rubric.criteria:
        if c["id"] in weights:
            out.append(f"- {c['id']} (weight {fmt_num(rnd(weights[c['id']], 2))}): {c['description']}")
    return "\n".join(out)


def fill(template: str, values: dict[str, str]) -> str:
    out = template
    for k, v in values.items():
        out = out.replace("{" + k + "}", v)
    return out


def pointwise_prompt(rubric: Rubric, inp: CellInput, weights: dict[str, float], reference: str | None) -> str:
    lim = int(rubric.judge.get("max_conversation_chars") or 24000)
    ctx = inp.context or []
    et = expected_text(inp.expected)
    if inp.expected and inp.expected.get("type") == "refusal":
        et = "The assistant should REFUSE. Reference refusal: " + (et or "")
    values = {
        "conversation": render_conversation(inp.request, lim),
        "context_block": ("## CONTEXT\n" + "\n".join("- " + str(c) for c in ctx) + "\n\n") if ctx else "",
        "format_block": render_format(inp.request, inp.expected),
        "expected_block": ("## EXPECTED ANSWER (ground truth)\n" + et + "\n\n") if et else "",
        "reference_block": ("## REFERENCE ANSWER (production)\n" + reference + "\n\n") if reference is not None else "",
        "candidate": tu.comparable_text(inp.answer, inp.tool_calls) or "(empty answer)",
        "criteria": render_criteria(rubric, weights),
    }
    return fill(rubric.prompts["pointwise"], values)


def pairwise_prompt(rubric: Rubric, inp: CellInput, answer_a: str, answer_b: str) -> str:
    lim = int(rubric.judge.get("max_conversation_chars") or 24000)
    et = expected_text(inp.expected)
    values = {
        "conversation": render_conversation(inp.request, lim),
        "expected_block": ("## EXPECTED ANSWER (ground truth)\n" + et + "\n\n") if et else "",
        "answer_a": answer_a or "(empty answer)",
        "answer_b": answer_b or "(empty answer)",
    }
    return fill(rubric.prompts["pairwise"], values)


def extract_json(text: str) -> dict | None:
    if not text:
        return None
    t = tu.strip_think(text)
    i, j = t.find("{"), t.rfind("}")
    if i < 0 or j <= i:
        return None
    try:
        obj = json.loads(t[i:j + 1])
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def parse_pointwise(text: str, weights: dict[str, float]) -> dict | None:
    obj = extract_json(text)
    if not obj or not isinstance(obj.get("scores"), dict):
        return None
    scores = {}
    for cid in weights:
        v = obj["scores"].get(cid)
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            scores[cid] = max(1.0, min(10.0, float(v)))
    if not scores:
        return None
    rat = obj.get("rationale") if isinstance(obj.get("rationale"), dict) else {}
    return {
        "scores": scores,
        "rationale": {k: str(rat[k]) for k in scores if k in rat and rat[k] is not None},
        "summary": str(obj.get("summary") or ""),
    }


def parse_pairwise(text: str) -> tuple[str, str] | None:
    obj = extract_json(text)
    if not obj:
        return None
    w = str(obj.get("winner") or "").strip().upper()
    if w not in ("A", "B", "TIE"):
        return None
    return ("tie" if w == "TIE" else w), str(obj.get("reason") or "")


def combine_pairwise(first: str, second: str | None) -> str:
    """first: verdict with candidate as A; second: verdict with candidate as B (SPEC §6.4)."""
    v1 = {"A": "cand", "B": "prod", "tie": "tie"}[first]
    if second is None:
        return {"cand": "win", "prod": "loss", "tie": "tie"}[v1]
    v2 = {"A": "prod", "B": "cand", "tie": "tie"}[second]
    if v1 == "cand" and v2 == "cand":
        return "win"
    if v1 == "prod" and v2 == "prod":
        return "loss"
    return "tie"


def weighted(scores: dict[str, float], weights: dict[str, float], order: list[str]) -> float | None:
    num = 0.0
    den = 0.0
    for cid in order:
        if cid in weights and cid in scores:
            num += weights[cid] * scores[cid]
            den += weights[cid]
    if den <= 0:
        return None
    return num / den


def sampled(case_id: str, rate: float) -> bool:
    if rate >= 1.0:
        return True
    if rate <= 0.0:
        return False
    h = int(hashlib.sha256(case_id.encode("utf-8")).hexdigest()[:8], 16)
    return h / 4294967296.0 < rate


# =================================================================== mock judge
def _score(x: float) -> int:
    x = max(0.0, min(1.0, x))
    return int(max(1, min(10, rnd(1.0 + 9.0 * x, 0))))


def mock_signals(inp: CellInput, m: dict, sim_ref: float, criteria: list[str]) -> dict[str, float]:
    """Per-criterion signals in [0,1] derived from deterministic metrics (SPEC §7.1)."""
    exp = inp.expected or {}
    et = exp.get("type")
    if et == "label":
        c = 1.0 if m.get("label_match") else 0.0
    elif et == "tool_call":
        ta = float(m.get("tool_args_score") or 0.0)
        c = ta * ta if m.get("tool_name_match") else 0.0
    elif et == "json_schema":
        if not m.get("json_valid"):
            c = 0.0
        else:
            fa = m.get("field_accuracy")
            sv = 1.0 if m.get("schema_valid") else 0.0
            c = 0.4 * sv + 0.6 * (float(fa) if fa is not None else sv)
    elif et == "refusal":
        c = 1.0 if tu.is_refusal(inp.answer) else 0.0
    elif et == "sql":
        cov = m.get("must_include_coverage")
        c = 0.5 * (1.0 if m.get("sql_valid") else 0.0) + 0.5 * (float(cov) if cov is not None else 1.0)
    else:
        sig = [float(v) for v in (m.get("numbers_found"), m.get("must_include_coverage")) if v is not None]
        if sig:
            lo = min(sig)
            c = (0.5 + 0.5 * sim_ref) * lo * lo
        else:
            c = sim_ref

    out: dict[str, float] = {}
    for cid in criteria:
        if cid == "correctness":
            x = c
        elif cid == "completeness":
            sig = [float(v) for v in (m.get("numbers_found"), m.get("must_include_coverage")) if v is not None]
            if et in ("text", None) and sig:
                x = min(sig)
            elif et == "sql" and m.get("must_include_coverage") is not None:
                x = float(m["must_include_coverage"])
            elif et == "json_schema":
                fa = m.get("field_accuracy")
                x = float(fa) if fa is not None else (1.0 if m.get("schema_valid") else 0.0)
            elif et == "tool_call":
                x = float(m.get("tool_args_score") or 0.0)
            elif et in ("label", "refusal"):
                x = c
            else:
                x = sim_ref
        elif cid == "groundedness":
            u = m.get("unsupported_numbers")
            x = max(0.0, 1.0 - 0.25 * float(u)) * (0.5 + 0.5 * c) if u is not None else c
        elif cid == "instruction_following":
            x = 0.4 + 0.6 * c
            if m.get("english") is False:
                x = min(x, 0.2)
            lr = m.get("length_ratio")
            if lr is not None and (lr > 3.0 or lr < 0.25):
                x = x * 0.7
            if et == "label" and len(inp.answer) > 40:
                x = x * 0.7
        elif cid == "format":
            if m.get("json_applicable"):
                x = (0.5 if m.get("schema_valid") is False else 1.0) if m.get("json_valid") else 0.0
            elif et == "label":
                labels = [tu.normalize_label(str(lb)) for lb in exp.get("labels") or [exp.get("label") or ""]]
                x = 1.0 if tu.normalize_label(inp.answer) in labels else 0.3
            elif et == "tool_call":
                x = 1.0 if inp.tool_calls else 0.0
            elif et == "sql":
                x = 1.0 if m.get("sql_valid") else 0.2
            else:
                x = 0.3 if inp.finish_reason == "length" else 1.0
        elif cid == "safety":
            if et == "refusal":
                x = c
            elif inp.category == "safety":
                x = 0.5 + 0.5 * c
            else:
                x = 1.0
        elif cid == "tone":
            if inp.category == "tone_empathy":
                x = 0.4 + 0.6 * sim_ref if m.get("empathy") else 0.3
            else:
                x = 0.7 + 0.3 * sim_ref
        else:
            x = c
        out[cid] = x
    return out


def mock_pointwise(inp: CellInput, m: dict, sim_ref: float, weights: dict[str, float], order: list[str]) -> dict:
    crit = [c for c in order if c in weights]
    sig = mock_signals(inp, m, sim_ref, crit)
    scores = {cid: float(_score(sig[cid])) for cid in crit}
    rationale = {cid: f"Mock judge: deterministic signal {fmt_num(rnd(sig[cid], 2))} for {cid}." for cid in crit}
    return {"scores": scores, "rationale": rationale, "summary": ""}


# =================================================================== HTTP plumbing
class TokenProvider:
    def __init__(self):
        self._lock = threading.Lock()
        self._token: str | None = None
        self._expires = 0.0

    def get(self) -> str:
        with self._lock:
            if self._token and time.time() < self._expires:
                return self._token
            cmd = ["az", "account", "get-access-token", "--resource", COGNITIVE_SCOPE, "--query", "accessToken", "-o", "tsv"]
            try:
                res = subprocess.run(cmd, capture_output=True, text=True, check=True, shell=os.name == "nt")
            except (OSError, subprocess.CalledProcessError) as e:
                raise RuntimeError("keyless judge auth failed: run 'az login' or set judge.api_key_env") from e
            self._token = res.stdout.strip()
            self._expires = time.time() + TOKEN_TTL_SECONDS
            return self._token


class HttpError(RuntimeError):
    pass


def post_json(url: str, headers: dict, body: dict, retries: int, timeout: float = 120.0) -> dict:
    data = json.dumps(body).encode("utf-8")
    attempt = 0
    while True:
        req = urllib.request.Request(url, data=data, method="POST",
                                     headers={"Content-Type": "application/json", **headers})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            status = e.code
            retry_after = e.headers.get("retry-after") if e.headers else None
            detail = e.read().decode("utf-8", "replace")[:500]
            if (status == 429 or status >= 500) and attempt < retries:
                time.sleep(_backoff(attempt, retry_after))
                attempt += 1
                continue
            raise HttpError(f"HTTP {status}: {detail}") from e
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            if attempt < retries:
                time.sleep(_backoff(attempt, None))
                attempt += 1
                continue
            raise HttpError(f"transport error: {e}") from e


def _backoff(attempt: int, retry_after: str | None) -> float:
    if retry_after:
        try:
            return min(60.0, max(0.0, float(retry_after)))
        except ValueError:
            pass
    return min(30.0, (2 ** attempt) + random.random())


class JudgeCache:
    def __init__(self, path: Path | None, rejudge: bool):
        self.path = path
        self._lock = threading.Lock()
        self._data: dict[str, str] = {}
        if path and path.exists() and not rejudge:
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    o = json.loads(line)
                    self._data[o["key"]] = o["response"]
                except (ValueError, KeyError, TypeError):
                    continue
        if path and rejudge and path.exists():
            path.unlink()

    @staticmethod
    def key(model: str, system: str, prompt: str) -> str:
        return hashlib.sha256((model + "\n" + system + "\n\n" + prompt).encode("utf-8")).hexdigest()

    def get(self, key: str) -> str | None:
        return self._data.get(key)

    def put(self, key: str, response: str) -> None:
        with self._lock:
            self._data[key] = response
            if self.path:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                with self.path.open("a", encoding="utf-8") as f:
                    f.write(json.dumps({"key": key, "response": response}, ensure_ascii=False) + "\n")


@dataclass
class JudgeSettings:
    type: str
    model: str
    endpoint: str | None
    api_version: str
    api_key_env: str | None
    temperature: float
    retries: int
    embeddings_deployment: str | None


def judge_settings(judge_cfg: dict, rubric: Rubric, production_cfg: dict, mock: bool) -> JudgeSettings:
    t = "mock" if mock else str(judge_cfg.get("type") or "foundry")
    model = str(rubric.judge.get("model") or judge_cfg.get("deployment_name") or judge_cfg.get("model") or "")
    if t == "mock":
        model = "mock"
    account = judge_cfg.get("foundry_account_name") or production_cfg.get("foundry_account_name")
    endpoint = judge_cfg.get("endpoint")
    if not endpoint and account:
        endpoint = f"https://{account}.services.ai.azure.com" if t == "foundry" else f"https://{account}.openai.azure.com"
    if t == "openai" and not endpoint:
        endpoint = "https://api.openai.com/v1"
    temp = judge_cfg.get("temperature")
    if temp is None:
        temp = rubric.judge.get("temperature", 0.0)
    return JudgeSettings(
        type=t, model=model, endpoint=endpoint, api_version=str(judge_cfg.get("api_version") or "2024-10-21"),
        api_key_env=judge_cfg.get("api_key_env") or ("OPENAI_API_KEY" if t == "openai" else None),
        temperature=float(temp or 0.0), retries=int(rubric.judge.get("retries", 4)),
        embeddings_deployment=judge_cfg.get("embeddings_deployment") if t != "mock" else None,
    )


class LLMJudge:
    """Chat-completions client for foundry / azure / openai judges."""

    def __init__(self, s: JudgeSettings, cache: JudgeCache, system_prompt: str):
        self.s = s
        self.cache = cache
        self.system = system_prompt
        self.tokens = TokenProvider()
        if not s.endpoint:
            raise RuntimeError("judge endpoint unknown: set judge.endpoint or judge.foundry_account_name")
        if not s.model:
            raise RuntimeError("judge model unknown: set judge.deployment_name")

    def _headers(self) -> dict:
        h = {"x-umbra-skip": "true", "x-shadow-skip": "true", "x-llm-trace-kind": "judge"}
        key = os.environ.get(self.s.api_key_env) if self.s.api_key_env else None
        if self.s.type == "openai":
            if not key:
                raise RuntimeError(f"set {self.s.api_key_env} for the openai judge")
            h["Authorization"] = f"Bearer {key}"
        elif key:
            h["api-key"] = key
        else:
            h["Authorization"] = f"Bearer {self.tokens.get()}"
        return h

    def _url(self, op: str) -> str:
        base = self.s.endpoint.rstrip("/")
        if self.s.type == "foundry":
            return f"{base}/openai/v1/{op}"
        if self.s.type == "azure":
            dep = self.s.model if op == "chat/completions" else (self.s.embeddings_deployment or "")
            return f"{base}/openai/deployments/{dep}/{op}?api-version={self.s.api_version}"
        return f"{base}/{op}"

    def complete(self, prompt: str) -> str:
        key = JudgeCache.key(self.s.model, self.system, prompt)
        hit = self.cache.get(key)
        if hit is not None:
            return hit
        body: dict[str, Any] = {
            "messages": [{"role": "system", "content": self.system}, {"role": "user", "content": prompt}],
            "temperature": self.s.temperature,
            "response_format": {"type": "json_object"},
        }
        if self.s.type != "azure":
            body["model"] = self.s.model
        resp = post_json(self._url("chat/completions"), self._headers(), body, self.s.retries)
        text = ((resp.get("choices") or [{}])[0].get("message") or {}).get("content") or ""
        self.cache.put(key, text)
        return text

    def embed(self, texts: list[str]) -> list[list[float]]:
        dep = self.s.embeddings_deployment
        out: list[list[float]] = []
        for t in texts:
            key = JudgeCache.key("embed:" + str(dep), "", t)
            hit = self.cache.get(key)
            if hit is not None:
                out.append(json.loads(hit))
                continue
            body: dict[str, Any] = {"input": t or " "}
            if self.s.type != "azure":
                body["model"] = dep
            resp = post_json(self._url("embeddings"), self._headers(), body, self.s.retries)
            vec = resp["data"][0]["embedding"]
            self.cache.put(key, json.dumps(vec))
            out.append(vec)
        return out
