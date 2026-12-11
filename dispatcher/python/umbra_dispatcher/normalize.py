"""Provider-neutral request normalisation (mirrors the umbra-shadow-capture APIM fragment)."""

from __future__ import annotations

import copy
import json
from typing import Any

from .config import Candidate

# Same list as fragment-umbra-shadow-capture.xml
DROP_PARAMS = (
    "stream",
    "stream_options",
    "store",
    "metadata",
    "service_tier",
    "prediction",
    "modalities",
    "audio",
    "data_sources",
    "user_security_context",
    "reasoning_effort",
    "verbosity",
    "prompt_cache_key",
    "safety_identifier",
    "web_search_options",
    "logit_bias",
)


def parse_request(request: Any) -> dict[str, Any] | None:
    """Accept the request as an object or a JSON string (APIM sends a string); None when unusable."""
    if request is None:
        return None
    if isinstance(request, (bytes, bytearray)):
        request = request.decode("utf-8", errors="replace")
    if isinstance(request, str):
        if not request.strip():
            return None
        try:
            request = json.loads(request)
        except json.JSONDecodeError:
            return None
    if not isinstance(request, dict) or not isinstance(request.get("messages"), list):
        return None
    return request


def neutralize(body: dict[str, Any]) -> dict[str, Any]:
    """Provider-neutral copy: drop OpenAI/Azure-only fields, max_completion_tokens->max_tokens, developer->system."""
    b = copy.deepcopy(body)
    for p in DROP_PARAMS:
        b.pop(p, None)
    if "max_completion_tokens" in b:
        if b.get("max_tokens") is None:
            b["max_tokens"] = b["max_completion_tokens"]
        b.pop("max_completion_tokens")
    for m in b.get("messages") or []:
        if isinstance(m, dict) and m.get("role") == "developer":
            m["role"] = "system"
    return b


def build_candidate_body(body: dict[str, Any], candidate: Candidate) -> dict[str, Any]:
    """Neutral body -> candidate body: drop_params, request_overrides merge, min_max_tokens floor, model."""
    b = neutralize(body)
    for p in candidate.drop_params:
        b.pop(p, None)
    for k, v in candidate.request_overrides.items():
        b[k] = copy.deepcopy(v)
    floor = candidate.min_max_tokens
    if floor > 0:
        mt = b.get("max_tokens")
        if not isinstance(mt, (int, float)) or mt < floor:
            b["max_tokens"] = floor
    b["model"] = candidate.model
    return b
