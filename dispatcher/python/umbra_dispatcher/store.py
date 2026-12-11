"""Result sinks for umbra-capture/v1 records: blob | cosmos | table | local (JSONL).

All sinks are idempotent for a given correlation id (overwrite / upsert), so Event Hub redeliveries do not
create duplicates (the local sink appends; it is meant for tests and replays).
"""

from __future__ import annotations

import json
import os
import re
import threading
from datetime import datetime, timezone
from typing import Any, Protocol

TABLE_CHUNK_CHARS = 32000


class ResultStore(Protocol):
    def write(self, correlation_id: str, records: list[dict[str, Any]], per_record: bool = False) -> None: ...


def _dumps(record: dict[str, Any]) -> str:
    return json.dumps(record, ensure_ascii=False, separators=(",", ":"))


def _record_date(records: list[dict[str, Any]]) -> datetime:
    for r in records:
        ts = r.get("timestamp")
        if isinstance(ts, str) and ts:
            try:
                dt = datetime.fromisoformat(ts.replace("Z", "+00:00"))
                return dt.astimezone(timezone.utc) if dt.tzinfo else dt.replace(tzinfo=timezone.utc)
            except ValueError:
                continue
    return datetime.now(timezone.utc)


def _safe(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]", "_", value) or "unknown"


def blob_path(correlation_id: str, records: list[dict[str, Any]], model_id: str | None = None) -> str:
    """captures/<yyyy>/<mm>/<dd>/<correlation_id>.jsonl, or <correlation_id>.<model_id>.jsonl for one record."""
    d = _record_date(records)
    suffix = f".{_safe(model_id)}" if model_id else ""
    return f"captures/{d:%Y}/{d:%m}/{d:%d}/{_safe(correlation_id)}{suffix}.jsonl"


class LocalStore:
    def __init__(self, path: str):
        self.path = path
        self._lock = threading.Lock()
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)

    def write(self, correlation_id: str, records: list[dict[str, Any]], per_record: bool = False) -> None:
        with self._lock, open(self.path, "a", encoding="utf-8") as fh:
            for r in records:
                fh.write(_dumps(r) + "\n")


class BlobStore:
    """One block blob per correlation id (production + all candidate records), overwritten on replay.

    per_record=True (apim-fanout mode, where production and candidate records arrive as separate events)
    writes one blob per record, <correlation_id>.<model_id>.jsonl, so records never overwrite each other.
    """

    def __init__(self, account_url: str, container: str, credential: Any = None):
        from azure.storage.blob import BlobServiceClient

        from .providers import azure_credential

        self._svc = BlobServiceClient(account_url=account_url, credential=credential or azure_credential())
        self._container = self._svc.get_container_client(container)

    def write(self, correlation_id: str, records: list[dict[str, Any]], per_record: bool = False) -> None:
        from azure.storage.blob import ContentSettings

        if per_record:
            batches = [(blob_path(correlation_id, [r], str(r.get("model_id") or "unknown")), [r]) for r in records]
        else:
            batches = [(blob_path(correlation_id, records), records)]
        for path, recs in batches:
            self._container.upload_blob(
                path,
                "".join(_dumps(r) + "\n" for r in recs).encode("utf-8"),
                overwrite=True,
                content_settings=ContentSettings(content_type="application/x-ndjson"),
            )


class CosmosStore:
    """Upsert each record as an item: id = request_id, partition key /correlation_id."""

    def __init__(self, endpoint: str, database: str, container: str, credential: Any = None):
        from azure.cosmos import CosmosClient

        from .providers import azure_credential

        self._client = CosmosClient(endpoint, credential=credential or azure_credential())
        self._container = self._client.get_database_client(database).get_container_client(container)

    def write(self, correlation_id: str, records: list[dict[str, Any]], per_record: bool = False) -> None:
        for r in records:
            item = dict(r)
            item["id"] = str(r.get("request_id") or f"{correlation_id}:{r.get('model_id')}")
            item["correlation_id"] = correlation_id
            self._container.upsert_item(item)


def _table_key(value: str) -> str:
    return re.sub(r"[/\\#?\x00-\x1f\x7f-\x9f]", "_", value)[:512] or "_"


def table_entity(correlation_id: str, record: dict[str, Any]) -> dict[str, Any]:
    """PartitionKey correlation_id, RowKey model_id, JSON in "record" (+ record_1..n when > 32K chars)."""
    payload = _dumps(record)
    chunks = [payload[i : i + TABLE_CHUNK_CHARS] for i in range(0, len(payload), TABLE_CHUNK_CHARS)] or [""]
    entity: dict[str, Any] = {
        "PartitionKey": _table_key(correlation_id),
        "RowKey": _table_key(str(record.get("model_id") or "unknown")),
        "role": record.get("role"),
        "status": int(record.get("status") or 0),
        "record_chunks": len(chunks),
        "record": chunks[0],
    }
    for i, chunk in enumerate(chunks[1:], start=1):
        entity[f"record_{i}"] = chunk
    return entity


def table_record(entity: dict[str, Any]) -> dict[str, Any]:
    n = int(entity.get("record_chunks") or 1)
    return json.loads(entity["record"] + "".join(entity.get(f"record_{i}", "") for i in range(1, n)))


class TableStore:
    def __init__(self, endpoint: str, table: str, credential: Any = None):
        from azure.data.tables import TableServiceClient

        from .providers import azure_credential

        svc = TableServiceClient(endpoint=endpoint, credential=credential or azure_credential())
        self._table = svc.get_table_client(table)

    def write(self, correlation_id: str, records: list[dict[str, Any]], per_record: bool = False) -> None:
        from azure.data.tables import UpdateMode

        for r in records:
            self._table.upsert_entity(table_entity(correlation_id, r), mode=UpdateMode.REPLACE)


def make_store(kind: str | None = None, path: str | None = None) -> ResultStore:
    """Build the sink from UMBRA_RESULTS_* / UMBRA_COSMOS_* / UMBRA_TABLE_* env vars."""
    env = os.environ
    kind = (kind or env.get("UMBRA_RESULTS_STORE") or "blob").lower()
    if kind == "local":
        return LocalStore(path or env.get("UMBRA_RESULTS_PATH") or "results/captures.jsonl")
    if kind == "blob":
        return BlobStore(_req("UMBRA_RESULTS_ACCOUNT_URL"), env.get("UMBRA_RESULTS_CONTAINER") or "umbra-results")
    if kind == "cosmos":
        return CosmosStore(
            _req("UMBRA_COSMOS_ENDPOINT"),
            env.get("UMBRA_COSMOS_DATABASE") or "umbra",
            env.get("UMBRA_COSMOS_CONTAINER") or "captures",
        )
    if kind == "table":
        return TableStore(_req("UMBRA_TABLE_ENDPOINT"), env.get("UMBRA_TABLE_NAME") or "umbracaptures")
    raise ValueError(f"unknown results store {kind!r} (blob | cosmos | table | local)")


def _req(name: str) -> str:
    v = os.environ.get(name, "").strip()
    if not v:
        raise ValueError(f"environment variable {name} is required for this results store")
    return v
