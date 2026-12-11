"""Event Hub record (umbra-request/v1, role production) -> umbra-capture/v1 production + candidate records."""

from __future__ import annotations

import asyncio
import json
import logging
import uuid
from datetime import datetime, timezone
from typing import Any, Iterable

from . import CAPTURE_SCHEMA, __version__
from .config import Candidate, DispatcherConfig
from .dispatch import CallResult, Dispatcher
from .normalize import neutralize, parse_request
from .store import ResultStore

log = logging.getLogger("umbra.dispatcher")

UMBRA_NAMESPACE = uuid.uuid5(uuid.NAMESPACE_DNS, "umbra.dev")


def candidate_request_id(correlation_id: str, candidate_id: str) -> str:
    """Deterministic id so redelivered events upsert the same record (idempotency)."""
    return str(uuid.uuid5(UMBRA_NAMESPACE, f"{correlation_id}/{candidate_id}"))


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def parse_event(body: Any) -> dict[str, Any] | None:
    if isinstance(body, dict):
        return body
    if isinstance(body, (bytes, bytearray, memoryview)):
        body = bytes(body).decode("utf-8", errors="replace")
    if isinstance(body, str):
        try:
            value = json.loads(body)
        except json.JSONDecodeError:
            return None
        return value if isinstance(value, dict) else None
    return None


def _int_or_zero(v: Any) -> int:
    try:
        return int(v)
    except (TypeError, ValueError):
        return 0


def production_record(rec: dict[str, Any]) -> dict[str, Any]:
    """Convert the APIM umbra-request/v1 record to umbra-capture/v1 (fields preserved, required keys ensured)."""
    out = dict(rec)
    cid = str(rec.get("correlation_id") or rec.get("request_id") or uuid.uuid4())
    out["schema"] = CAPTURE_SCHEMA
    out["role"] = "production"
    out["correlation_id"] = cid
    out["request_id"] = str(rec.get("request_id") or candidate_request_id(cid, "production"))
    out["case_id"] = str(rec.get("case_id") or "")
    out["model_id"] = "production"
    out["status"] = _int_or_zero(rec.get("status"))
    out.setdefault("timestamp", now_iso())
    out["provider_type"] = rec.get("provider_type") or "foundry"
    latency = rec.get("latency") if isinstance(rec.get("latency"), dict) else {}
    out["latency"] = {"total_ms": latency.get("total_ms"), "ttft_ms": latency.get("ttft_ms"), "gateway_ms": latency.get("gateway_ms")}
    if not isinstance(out.get("usage"), dict):
        out["usage"] = None
    if not isinstance(out.get("response"), dict):
        out["response"] = None
    return out


def apim_candidate_record(rec: dict[str, Any]) -> dict[str, Any]:
    """Normalise a candidate record produced by APIM itself (apim-fanout mode, umbra-candidates API)."""
    out = dict(rec)
    cid = str(rec.get("correlation_id") or rec.get("request_id") or uuid.uuid4())
    model_id = str(rec.get("model_id") or "unknown")
    out["schema"] = CAPTURE_SCHEMA
    out["role"] = "candidate"
    out["correlation_id"] = cid
    out["model_id"] = model_id
    out["request_id"] = str(rec.get("request_id") or candidate_request_id(cid, model_id))
    out["case_id"] = str(rec.get("case_id") or "")
    out["status"] = _int_or_zero(rec.get("status"))
    out.setdefault("timestamp", now_iso())
    out["provider_type"] = rec.get("provider_type") or "foundry"
    latency = rec.get("latency") if isinstance(rec.get("latency"), dict) else {}
    out["latency"] = {"total_ms": latency.get("total_ms"), "ttft_ms": latency.get("ttft_ms"), "gateway_ms": latency.get("gateway_ms")}
    for key in ("usage", "response"):
        if not isinstance(out.get(key), dict):
            out[key] = None
    out["request"] = None
    out["attempts"] = _int_or_zero(rec.get("attempts")) or 1
    if out.get("error") is not None and not isinstance(out["error"], str):
        out["error"] = json.dumps(out["error"])
    return out


def candidate_record(prod: dict[str, Any], candidate: Candidate, result: CallResult) -> dict[str, Any]:
    cid = prod["correlation_id"]
    rec: dict[str, Any] = {
        "schema": CAPTURE_SCHEMA,
        "role": "candidate",
        "correlation_id": cid,
        "request_id": candidate_request_id(cid, candidate.id),
        "case_id": prod.get("case_id") or "",
        "timestamp": now_iso(),
        "model_id": candidate.id,
        "display_name": candidate.display_name,
        "model": (result.response or {}).get("model") or result.model or candidate.model,
        "provider_type": candidate.type,
        "status": int(result.status),
        "stream": bool(result.stream),
        "latency": {"total_ms": result.total_ms, "ttft_ms": result.ttft_ms, "gateway_ms": None},
        "usage": result.usage,
        "request": None,
        "response": result.response,
        "error": result.error,
        "attempts": int(result.attempts),
        "dispatcher": f"umbra-dispatcher/{__version__}",
    }
    if prod.get("run_id"):
        rec["run_id"] = prod["run_id"]
    if isinstance(prod.get("repetition"), int):
        rec["repetition"] = prod["repetition"]
    return rec


async def process_event(
    record: Any,
    config: DispatcherConfig,
    dispatcher: Dispatcher,
    store: ResultStore | None = None,
    only: list[str] | None = None,
) -> list[dict[str, Any]]:
    """Process one Event Hub record. Returns the written records ([] when skipped).

    eventhub mode: production records are fanned out to the candidates; other roles are skipped.
    apim-fanout mode: APIM already called the candidates; every record is only normalised and persisted.
    """
    rec = parse_event(record)
    if rec is None:
        log.warning("skipping undecodable event")
        return []
    role = rec.get("role", "production")
    if not config.fans_out:
        if role == "production":
            out = [production_record(rec)]
        elif role == "candidate":
            out = [apim_candidate_record(rec)]
        else:
            log.warning("skipping record with unknown role %r", role)
            return []
        if store is not None:
            await asyncio.to_thread(store.write, out[0]["correlation_id"], out, True)
        return out
    if role != "production":
        return []
    prod = production_record(rec)
    out = [prod]
    body = parse_request(rec.get("request"))
    if body is None:
        log.warning("correlation %s: request missing, truncated or not a chat body; candidates not called", prod["correlation_id"])
    elif rec.get("request_truncated"):
        log.warning("correlation %s: request truncated by APIM (max_body_chars); candidates not called", prod["correlation_id"])
    else:
        results = await dispatcher.fan_out(neutralize(body), config.enabled_candidates(only), prod["correlation_id"])
        out.extend(candidate_record(prod, c, r) for c, r in results)
    if store is not None:
        await asyncio.to_thread(store.write, prod["correlation_id"], out)
    return out


async def process_events(
    events: Iterable[Any],
    config: DispatcherConfig,
    dispatcher: Dispatcher,
    store: ResultStore | None = None,
    only: list[str] | None = None,
    raise_errors: bool = False,
) -> list[list[dict[str, Any]]]:
    """Process a batch concurrently (candidate concurrency is bounded by the per-candidate semaphores).

    Candidate call failures never raise (they become records); an exception here means the event could not
    be decoded/persisted. With raise_errors=True the first such exception is re-raised after the whole batch
    ran, so the Functions host can retry the batch (safe: deterministic ids + overwrite/upsert sinks).
    """
    tasks = [process_event(e, config, dispatcher, store, only) for e in events]
    results = await asyncio.gather(*tasks, return_exceptions=True)
    out: list[list[dict[str, Any]]] = []
    errors: list[BaseException] = []
    for r in results:
        if isinstance(r, BaseException):
            log.error("event processing failed: %s", r, exc_info=r)
            errors.append(r)
            out.append([])
        else:
            out.append(r)
    if errors and raise_errors:
        raise errors[0]
    return out
