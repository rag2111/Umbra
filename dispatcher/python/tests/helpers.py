"""Test helpers: paths, sample records and a tiny JSON-schema checker (no jsonschema dependency)."""

from __future__ import annotations

import json
import os
import sys
from typing import Any

HERE = os.path.dirname(os.path.abspath(__file__))
PKG_ROOT = os.path.dirname(HERE)  # dispatcher/python
REPO_ROOT = os.path.abspath(os.path.join(PKG_ROOT, "..", ".."))
SCHEMA_PATH = os.path.join(REPO_ROOT, "evaluator", "schema", "capture.schema.json")
EXAMPLE_CONFIG = os.path.join(REPO_ROOT, "config", "umbra.config.example.yaml")

if PKG_ROOT not in sys.path:
    sys.path.insert(0, PKG_ROOT)

try:
    import httpx  # noqa: F401

    HAS_HTTPX = True
except ImportError:
    HAS_HTTPX = False

_TYPES = {
    "string": lambda v: isinstance(v, str),
    "integer": lambda v: isinstance(v, int) and not isinstance(v, bool),
    "number": lambda v: isinstance(v, (int, float)) and not isinstance(v, bool),
    "boolean": lambda v: isinstance(v, bool),
    "object": lambda v: isinstance(v, dict),
    "array": lambda v: isinstance(v, list),
    "null": lambda v: v is None,
}


def load_schema() -> dict[str, Any]:
    with open(SCHEMA_PATH, encoding="utf-8") as fh:
        return json.load(fh)


def schema_errors(value: Any, schema: dict[str, Any], path: str = "$") -> list[str]:
    errors: list[str] = []
    if "enum" in schema and value not in schema["enum"]:
        errors.append(f"{path}: {value!r} not in {schema['enum']}")
    if "type" in schema:
        types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(_TYPES[t](value) for t in types):
            errors.append(f"{path}: {value!r} is not of type {types}")
            return errors
    if "minimum" in schema and isinstance(value, (int, float)) and value < schema["minimum"]:
        errors.append(f"{path}: {value} < minimum {schema['minimum']}")
    if isinstance(value, dict):
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}: missing required key {key!r}")
        for key, sub in (schema.get("properties") or {}).items():
            if key in value:
                errors.extend(schema_errors(value[key], sub, f"{path}.{key}"))
    return errors


def production_event(correlation_id: str = "corr-1", **overrides: Any) -> dict[str, Any]:
    """An umbra-request/v1 record exactly as fragment-umbra-capture-log.xml emits it."""
    request = {
        "messages": [
            {"role": "developer", "content": "You are a helpful support agent."},
            {"role": "user", "content": "Where is my order 42?"},
        ],
        "max_tokens": 256,
        "temperature": 0.1,
    }
    rec = {
        "schema": "umbra-request/v1",
        "role": "production",
        "correlation_id": correlation_id,
        "request_id": f"req-{correlation_id}",
        "case_id": "case-001",
        "timestamp": "2026-12-11T10:00:00.0000000Z",
        "gateway": "apim-contoso",
        "api": "umbra-openai",
        "operation": "chat-completions",
        "model_id": "production",
        "model": "gpt-4o-prod",
        "provider_type": "foundry",
        "client_app": "",
        "status": 200,
        "stream": False,
        "latency": {"total_ms": 812.4, "gateway_ms": 830.1, "ttft_ms": None},
        "usage": {"prompt_tokens": 30, "completion_tokens": 12, "total_tokens": 42},
        "request": json.dumps(request),
        "request_truncated": False,
        "response": {"model": "gpt-4o", "content": "It ships tomorrow.", "tool_calls": None, "finish_reason": "stop"},
        "error": None,
    }
    rec.update(overrides)
    return rec
