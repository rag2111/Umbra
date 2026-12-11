"""One normalised OpenAI-compatible chat-completions client description per provider type.

Every provider is reduced to ``(url, headers)``; the HTTP call itself (retries, streaming, timing) lives in
``dispatch.py`` so all providers behave identically. To add a provider type, add a branch to
``build_provider`` that returns a :class:`Provider` (see dispatcher/README.md).
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import time
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable

from .config import Candidate
from .secrets import get_secret

COGNITIVE_SCOPE = "https://cognitiveservices.azure.com/.default"

_credential = None
_token_cache: dict[str, tuple[str, float]] = {}


def azure_credential():
    """ManagedIdentityCredential when AZURE_CLIENT_ID is set (user-assigned identity), else DefaultAzureCredential."""
    global _credential
    if _credential is None:
        from azure.identity import DefaultAzureCredential, ManagedIdentityCredential

        client_id = os.environ.get("AZURE_CLIENT_ID")
        if client_id and os.environ.get("UMBRA_USE_DEFAULT_CREDENTIAL", "").lower() != "true":
            _credential = ManagedIdentityCredential(client_id=client_id)
        else:
            _credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
    return _credential


async def entra_token(scope: str = COGNITIVE_SCOPE) -> str:
    cached = _token_cache.get(scope)
    if cached and cached[1] - 300 > time.time():
        return cached[0]
    tok = await asyncio.to_thread(azure_credential().get_token, scope)
    _token_cache[scope] = (tok.token, float(tok.expires_on))
    return tok.token


def foundry_endpoint(candidate: Candidate) -> str:
    """UMBRA_FOUNDRY_ENDPOINTS (JSON map keyed by candidate id or account name) or https://<account>.openai.azure.com."""
    raw = os.environ.get("UMBRA_FOUNDRY_ENDPOINTS", "").strip()
    if raw:
        try:
            endpoints = json.loads(raw)
        except json.JSONDecodeError:
            endpoints = {}
        for key in (candidate.id, candidate.foundry_account_name):
            if key and endpoints.get(key):
                return str(endpoints[key]).rstrip("/")
    if candidate.raw.get("endpoint"):
        return str(candidate.raw["endpoint"]).rstrip("/")
    if not candidate.foundry_account_name:
        raise ValueError(f"candidate {candidate.id}: foundry_account_name is required")
    return f"https://{candidate.foundry_account_name}.openai.azure.com"


def foundry_chat_url(endpoint: str) -> str:
    endpoint = endpoint.rstrip("/")
    if endpoint.endswith("/chat/completions"):
        return endpoint
    if endpoint.endswith("/openai/v1"):
        return endpoint + "/chat/completions"
    return endpoint + "/openai/v1/chat/completions"


HeaderFactory = Callable[[], Awaitable[dict[str, str]]]


@dataclass
class Provider:
    candidate_id: str
    provider_type: str
    url: str
    header_factory: HeaderFactory | None = None
    mock: bool = False
    static_headers: dict[str, str] = field(default_factory=dict)

    async def headers(self) -> dict[str, str]:
        h = {"Content-Type": "application/json", "Accept": "application/json", **self.static_headers}
        if self.header_factory is not None:
            h.update(await self.header_factory())
        return h


def _secret_header(name: str, secret: str, prefix: str = "") -> HeaderFactory:
    async def factory() -> dict[str, str]:
        value = await asyncio.to_thread(get_secret, secret)
        return {name: f"{prefix}{value}"}

    return factory


async def _bearer_entra() -> dict[str, str]:
    return {"Authorization": f"Bearer {await entra_token()}"}


def build_provider(candidate: Candidate, mock: bool = False) -> Provider:
    ctype = candidate.type
    if mock or ctype == "mock":
        return Provider(candidate.id, ctype, f"mock://{candidate.id}/chat/completions", mock=True)

    if candidate.uses_foundry:
        url = foundry_chat_url(foundry_endpoint(candidate))
        if str(candidate.auth).lower() == "key":
            secret = candidate.api_key_secret or f"{candidate.id}-api-key"
            return Provider(candidate.id, ctype, url, _secret_header("api-key", secret))
        return Provider(candidate.id, ctype, url, _bearer_entra)

    url = candidate.base_url + "/chat/completions"
    if ctype in ("fireworks", "external"):
        return Provider(candidate.id, ctype, url, _secret_header("Authorization", candidate.api_key_secret, "Bearer "))
    if ctype == "baseten":
        # Baseten's OpenAI-compatible endpoints accept "Authorization: Bearer <key>" (what the OpenAI SDK sends).
        return Provider(candidate.id, ctype, url, _secret_header("Authorization", candidate.api_key_secret, "Bearer "))
    if ctype == "selfhosted":
        auth = candidate.auth
        if isinstance(auth, dict):
            header = str(auth.get("header") or "Authorization")
            if header.lower() == "none" or not auth.get("secret"):
                return Provider(candidate.id, ctype, url)
            return Provider(candidate.id, ctype, url, _secret_header(header, str(auth["secret"]), str(auth.get("prefix") or "")))
        if candidate.api_key_secret and str(auth).lower() != "none":
            return Provider(candidate.id, ctype, url, _secret_header("Authorization", candidate.api_key_secret, "Bearer "))
        return Provider(candidate.id, ctype, url)
    raise ValueError(f"candidate {candidate.id}: unsupported provider type {ctype!r}")


# ------------------------------------------------------------------------------------------- mock


def mock_completion(body: dict[str, Any], candidate_id: str) -> tuple[dict[str, Any], float]:
    """Deterministic OpenAI-shaped completion and a simulated latency (ms); no network."""
    digest = hashlib.sha256((candidate_id + json.dumps(body, sort_keys=True)).encode()).hexdigest()
    last_user = ""
    for m in reversed(body.get("messages") or []):
        if isinstance(m, dict) and m.get("role") == "user":
            c = m.get("content")
            last_user = c if isinstance(c, str) else json.dumps(c)
            break
    content = f"[mock:{candidate_id}] {last_user[:200]}".strip()
    prompt_tokens = max(1, len(json.dumps(body.get("messages") or [])) // 4)
    completion_tokens = max(1, len(content) // 4)
    latency = 50.0 + int(digest[:4], 16) % 450
    return (
        {
            "id": f"mock-{digest[:16]}",
            "object": "chat.completion",
            "model": str(body.get("model") or candidate_id),
            "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
            "usage": {
                "prompt_tokens": prompt_tokens,
                "completion_tokens": completion_tokens,
                "total_tokens": prompt_tokens + completion_tokens,
            },
        },
        latency,
    )
