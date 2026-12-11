"""Secret resolution: env override ``UMBRA_SECRET_<NAME>`` first, then Azure Key Vault (cached)."""

from __future__ import annotations

import os
import threading

_cache: dict[str, str] = {}
_lock = threading.Lock()
_client = None


class SecretError(RuntimeError):
    pass


def env_name(secret_name: str) -> str:
    return "UMBRA_SECRET_" + secret_name.upper().replace("-", "_").replace(".", "_")


def _keyvault_client():
    global _client
    if _client is None:
        url = os.environ.get("UMBRA_KEYVAULT_URL", "").strip()
        if not url:
            raise SecretError("UMBRA_KEYVAULT_URL is not set and no UMBRA_SECRET_* override was found")
        from azure.keyvault.secrets import SecretClient  # lazy: optional for local runs

        from .providers import azure_credential

        _client = SecretClient(vault_url=url, credential=azure_credential())
    return _client


def get_secret(name: str) -> str:
    if not name:
        raise SecretError("empty secret name")
    override = os.environ.get(env_name(name))
    if override:
        return override
    with _lock:
        if name in _cache:
            return _cache[name]
    value = _keyvault_client().get_secret(name).value or ""
    with _lock:
        _cache[name] = value
    return value


def clear_cache() -> None:
    global _client
    with _lock:
        _cache.clear()
    _client = None
