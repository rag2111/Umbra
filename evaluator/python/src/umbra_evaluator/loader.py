"""Capture loading and normalisation (SPEC §3.2–3.4).

Accepted record schemas: umbra-capture/v1, umbra-request/v1 and the reference llm-trace/v1.
"""
from __future__ import annotations

import hashlib
import json
import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable, Iterator

from .textutil import normalize_tool_calls

CAPTURE_EXTS = (".jsonl", ".ndjson", ".json")


@dataclass
class Capture:
    correlation_id: str
    role: str                      # production | candidate
    model_id: str
    case_id: str
    repetition: int | None
    timestamp: str
    status: int
    total_ms: float | None
    ttft_ms: float | None
    prompt_tokens: int | None
    completion_tokens: int | None
    cached_tokens: int
    request: dict | None
    request_truncated: bool
    content: str | None
    tool_calls: list[dict]
    finish_reason: str | None
    error: str | None
    model: str | None
    seq: int = 0

    @property
    def ok(self) -> bool:
        return 200 <= self.status < 300

    @property
    def timeout(self) -> bool:
        return self.status in (0, 408, 504)


def _num(v: Any) -> float | None:
    if v is None or isinstance(v, bool):
        return None
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def _int(v: Any) -> int | None:
    if v is None or isinstance(v, bool):
        return None
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def _request(v: Any) -> dict | None:
    if v is None:
        return None
    if isinstance(v, dict):
        return v
    if isinstance(v, str):
        try:
            obj = json.loads(v)
            return obj if isinstance(obj, dict) else None
        except ValueError:
            return None
    return None


def normalize_record(r: dict) -> Capture | None:
    """Map one raw record to a Capture, or None when it must be ignored."""
    if not isinstance(r, dict):
        return None
    schema = r.get("schema") or ""
    if schema == "llm-trace/v1" or ("correlationId" in r and "correlation_id" not in r):
        kind = (r.get("kind") or "").lower()
        if kind in ("primary", "direct"):
            role, model_id = "production", "production"
        elif kind == "shadow":
            role, model_id = "candidate", str(r.get("alias") or r.get("model") or "shadow")
        else:
            return None
        usage = r.get("usage") or {}
        details = usage.get("prompt_tokens_details") or {}
        status = _int(r.get("statusCode"))
        return Capture(
            correlation_id=str(r.get("correlationId") or r.get("requestId") or ""),
            role=role, model_id=model_id,
            case_id=str(r.get("evalItemId") or ""),
            repetition=_int(r.get("repetition")),
            timestamp=str(r.get("timestamp") or ""),
            status=status if status is not None else 0,
            total_ms=_num(r.get("backendLatencyMs")),
            ttft_ms=_num(r.get("ttftMs")),
            prompt_tokens=_int(usage.get("prompt_tokens")),
            completion_tokens=_int(usage.get("completion_tokens")),
            cached_tokens=_int(details.get("cached_tokens")) or 0,
            request=_request(r.get("request")),
            request_truncated=bool(r.get("requestTruncated")),
            content=r.get("content") if isinstance(r.get("content"), str) else None,
            tool_calls=normalize_tool_calls(r.get("toolCalls")),
            finish_reason=r.get("finishReason"),
            error=r.get("error") if isinstance(r.get("error"), str) else None,
            model=r.get("responseModel") or r.get("model"),
        )
    if schema not in ("umbra-capture/v1", "umbra-request/v1"):
        return None
    role = r.get("role") or "production"
    if role not in ("production", "candidate"):
        return None
    lat = r.get("latency") or {}
    usage = r.get("usage") or {}
    details = usage.get("prompt_tokens_details") or {}
    resp = r.get("response") or {}
    status = _int(r.get("status"))
    model_id = str(r.get("model_id") or ("production" if role == "production" else ""))
    if role == "production":
        model_id = "production"
    return Capture(
        correlation_id=str(r.get("correlation_id") or ""),
        role=role, model_id=model_id,
        case_id=str(r.get("case_id") or ""),
        repetition=_int(r.get("repetition")),
        timestamp=str(r.get("timestamp") or ""),
        status=status if status is not None else 0,
        total_ms=_num(lat.get("total_ms")),
        ttft_ms=_num(lat.get("ttft_ms")),
        prompt_tokens=_int(usage.get("prompt_tokens")),
        completion_tokens=_int(usage.get("completion_tokens")),
        cached_tokens=_int(details.get("cached_tokens")) or 0,
        request=_request(r.get("request")),
        request_truncated=bool(r.get("request_truncated")),
        content=resp.get("content") if isinstance(resp.get("content"), str) else None,
        tool_calls=normalize_tool_calls(resp.get("tool_calls")),
        finish_reason=resp.get("finish_reason"),
        error=r.get("error") if isinstance(r.get("error"), str) else None,
        model=resp.get("model") or r.get("model"),
    )


# ------------------------------------------------------------------ sources
def _parse_text(text: str) -> Iterator[dict]:
    s = text.lstrip("\ufeff")
    stripped = s.strip()
    if stripped.startswith("["):
        try:
            arr = json.loads(stripped)
            for o in arr:
                if isinstance(o, dict):
                    yield o
            return
        except ValueError:
            pass
    for line in s.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            o = json.loads(line)
        except ValueError:
            continue
        if isinstance(o, dict):
            yield o


def _files(path: Path) -> list[Path]:
    if path.is_file():
        return [path]
    files = [p for p in path.rglob("*") if p.is_file() and p.suffix.lower() in CAPTURE_EXTS]
    return sorted(files, key=lambda p: p.relative_to(path).as_posix())


def iter_raw(source: str) -> Iterator[dict]:
    if source.startswith("blob://"):
        yield from _iter_blob(source)
    elif source.startswith("cosmos://"):
        yield from _iter_cosmos(source)
    else:
        p = Path(source)
        if not p.exists():
            raise FileNotFoundError(f"input not found: {source}")
        for f in _files(p):
            yield from _parse_text(f.read_text(encoding="utf-8"))


def _iter_blob(source: str) -> Iterator[dict]:  # pragma: no cover - needs Azure
    try:
        from azure.storage.blob import BlobServiceClient  # type: ignore
    except ImportError as e:
        raise RuntimeError("blob:// input needs: pip install 'umbra-evaluator[azure]'") from e
    rest = source[len("blob://"):]
    container, _, prefix = rest.partition("/")
    conn = os.environ.get("AZURE_STORAGE_CONNECTION_STRING")
    if conn:
        svc = BlobServiceClient.from_connection_string(conn)
    else:
        account = os.environ.get("UMBRA_STORAGE_ACCOUNT")
        if not account:
            raise RuntimeError("set UMBRA_STORAGE_ACCOUNT (or AZURE_STORAGE_CONNECTION_STRING) for blob:// input")
        from azure.identity import DefaultAzureCredential  # type: ignore
        svc = BlobServiceClient(f"https://{account}.blob.core.windows.net", credential=DefaultAzureCredential())
    cc = svc.get_container_client(container)
    names = sorted(b.name for b in cc.list_blobs(name_starts_with=prefix or None))
    for name in names:
        if not name.lower().endswith(CAPTURE_EXTS):
            continue
        data = cc.download_blob(name).readall().decode("utf-8")
        yield from _parse_text(data)


def _iter_cosmos(source: str) -> Iterator[dict]:  # pragma: no cover - needs Azure
    try:
        from azure.cosmos import CosmosClient  # type: ignore
    except ImportError as e:
        raise RuntimeError("cosmos:// input needs: pip install 'umbra-evaluator[azure]'") from e
    rest = source[len("cosmos://"):]
    db, _, container = rest.partition("/")
    db = db or os.environ.get("UMBRA_COSMOS_DATABASE", "umbra")
    container = container or os.environ.get("UMBRA_COSMOS_CONTAINER", "captures")
    endpoint = os.environ.get("UMBRA_COSMOS_ENDPOINT")
    if not endpoint:
        raise RuntimeError("set UMBRA_COSMOS_ENDPOINT for cosmos:// input")
    key = os.environ.get("UMBRA_COSMOS_KEY")
    if key:
        client = CosmosClient(endpoint, credential=key)
    else:
        from azure.identity import DefaultAzureCredential  # type: ignore
        client = CosmosClient(endpoint, credential=DefaultAzureCredential())
    cont = client.get_database_client(db).get_container_client(container)
    for item in cont.query_items("SELECT * FROM c", enable_cross_partition_query=True):
        yield {k: v for k, v in item.items() if not k.startswith("_")}


# ------------------------------------------------------------------ grouping
@dataclass
class CallGroup:
    correlation_id: str
    production: Capture | None = None
    candidates: dict[str, Capture] = field(default_factory=dict)

    @property
    def case_id(self) -> str:
        if self.production and self.production.case_id:
            return self.production.case_id
        for c in self.candidates.values():
            if c.case_id:
                return c.case_id
        return ""

    @property
    def timestamp(self) -> str:
        return self.production.timestamp if self.production else ""


def _better(old: Capture, new: Capture) -> Capture:
    if old.ok and not new.ok:
        return old
    return new


def group_captures(records: Iterable[dict]) -> tuple[dict[str, CallGroup], int]:
    groups: dict[str, CallGroup] = {}
    ignored = 0
    for seq, raw in enumerate(records):
        c = normalize_record(raw)
        if c is None or not c.correlation_id:
            ignored += 1
            continue
        c.seq = seq
        g = groups.setdefault(c.correlation_id, CallGroup(c.correlation_id))
        if c.role == "production":
            g.production = c if g.production is None else _better(g.production, c)
        else:
            old = g.candidates.get(c.model_id)
            g.candidates[c.model_id] = c if old is None else _better(old, c)
    return groups, ignored


def organic_case_id(request: dict | None, correlation_id: str) -> str:
    text = last_user_text(request)
    basis = text if text else correlation_id
    return "organic:" + hashlib.sha256(basis.encode("utf-8")).hexdigest()[:12]


def message_text(content: Any) -> str:
    if content is None:
        return ""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for p in content:
            if isinstance(p, dict) and isinstance(p.get("text"), str):
                parts.append(p["text"])
            elif isinstance(p, str):
                parts.append(p)
        return "\n".join(parts)
    return str(content)


def last_user_text(request: dict | None) -> str:
    if not request:
        return ""
    for m in reversed(request.get("messages") or []):
        if isinstance(m, dict) and m.get("role") == "user":
            return message_text(m.get("content"))
    return ""
