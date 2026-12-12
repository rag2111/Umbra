"""Load umbra.config.yaml and apply dispatcher defaults.

Source order: ``UMBRA_CONFIG_B64`` (base64 YAML or JSON, set by Terraform) > explicit path >
``UMBRA_CONFIG_PATH`` > ``config/umbra.config.yaml``. PyYAML is used when installed; otherwise a small
parser for the documented YAML subset (block maps/lists, flow maps/lists, comments) is used.
"""

from __future__ import annotations

import base64
import json
import os
import re
from dataclasses import dataclass, field
from typing import Any

FOUNDRY_PROVISIONED_TYPES = ("foundry", "fireworks-foundry", "baseten-foundry")
PROVIDER_TYPES = (*FOUNDRY_PROVISIONED_TYPES, "custom-foundry", "external", "mock")
SHADOW_MODES = ("eventhub", "apim-fanout")

DEFAULT_TIMEOUT_SECONDS = 120.0
DEFAULT_RETRIES = 2
DEFAULT_MAX_CONCURRENCY = 8


class ConfigError(ValueError):
    pass


@dataclass
class Candidate:
    id: str
    type: str
    model: str
    enabled: bool = True
    display_name: str = ""
    timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS
    retries: int = DEFAULT_RETRIES
    max_concurrency: int = DEFAULT_MAX_CONCURRENCY
    min_max_tokens: int = 0
    drop_params: list[str] = field(default_factory=list)
    request_overrides: dict[str, Any] = field(default_factory=dict)
    base_url: str = ""
    api_key_secret: str = ""
    foundry_account_name: str = ""
    deployment_name: str = ""
    auth: Any = None
    raw: dict[str, Any] = field(default_factory=dict)

    @property
    def uses_foundry(self) -> bool:
        """True when the call goes to a Foundry account (*-foundry types; custom-foundry only without base_url)."""
        return uses_foundry_endpoint(self.type, self.base_url)


def uses_foundry_endpoint(ctype: str, base_url: Any) -> bool:
    return ctype in FOUNDRY_PROVISIONED_TYPES or (ctype == "custom-foundry" and not base_url)


@dataclass
class DispatcherConfig:
    raw: dict[str, Any]
    candidates: list[Candidate]
    stream: bool = False
    default_timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS
    default_retries: int = DEFAULT_RETRIES
    default_max_concurrency: int = DEFAULT_MAX_CONCURRENCY
    results_store: str = "blob"
    mode_override: str | None = None

    @property
    def shadow_mode(self) -> str:
        """mode_override (CLI replay) > UMBRA_SHADOW_MODE env (set by Terraform) > apim.shadow.mode > "eventhub"."""
        mode = (self.mode_override or os.environ.get("UMBRA_SHADOW_MODE", "")).strip().lower()
        if not mode:
            mode = str(((self.raw.get("apim") or {}).get("shadow") or {}).get("mode") or "eventhub").strip().lower()
        if mode not in SHADOW_MODES:
            raise ConfigError(f"unsupported shadow mode {mode!r} (eventhub | apim-fanout)")
        return mode

    @property
    def fans_out(self) -> bool:
        """False in apim-fanout mode: APIM already called the candidates, the dispatcher only persists."""
        return self.shadow_mode != "apim-fanout"

    @property
    def production(self) -> dict[str, Any]:
        return self.raw.get("production") or {}

    def enabled_candidates(self, only: list[str] | None = None) -> list[Candidate]:
        selected = [c for c in self.candidates if c.enabled]
        if only:
            wanted = set(only)
            unknown = wanted - {c.id for c in self.candidates}
            if unknown:
                raise ConfigError(f"unknown candidate id(s): {', '.join(sorted(unknown))}")
            selected = [c for c in self.candidates if c.id in wanted]
        return selected

    def candidate(self, candidate_id: str) -> Candidate:
        for c in self.candidates:
            if c.id == candidate_id:
                return c
        raise ConfigError(f"unknown candidate id: {candidate_id}")


# --------------------------------------------------------------------------------------------- YAML


def _strip_comment(line: str) -> str:
    out, quote = [], None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
        elif ch in ("'", '"'):
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t"):
            break
        out.append(ch)
    return "".join(out).rstrip()


def _split_flow(text: str) -> list[str]:
    parts, depth, quote, cur = [], 0, None, []
    for ch in text:
        if quote:
            cur.append(ch)
            if ch == quote:
                quote = None
            continue
        if ch in ("'", '"'):
            quote = ch
        elif ch in "[{":
            depth += 1
        elif ch in "]}":
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append("".join(cur).strip())
            cur = []
            continue
        cur.append(ch)
    tail = "".join(cur).strip()
    if tail:
        parts.append(tail)
    return parts


def _split_key(text: str) -> tuple[str, str] | None:
    quote = None
    for i, ch in enumerate(text):
        if quote:
            if ch == quote:
                quote = None
        elif ch in ("'", '"'):
            quote = ch
        elif ch == ":" and (i + 1 == len(text) or text[i + 1] in " \t"):
            return _scalar(text[:i].strip()), text[i + 1 :].strip()
    return None


def _scalar(text: str) -> Any:
    t = text.strip()
    if t == "":
        return None
    if t.startswith("{") and t.endswith("}"):
        result = {}
        for part in _split_flow(t[1:-1]):
            kv = _split_key(part)
            if kv is None:
                raise ConfigError(f"invalid flow mapping entry: {part!r}")
            result[str(kv[0])] = _scalar(kv[1])
        return result
    if t.startswith("[") and t.endswith("]"):
        return [_scalar(p) for p in _split_flow(t[1:-1])]
    if len(t) >= 2 and t[0] == t[-1] and t[0] in ("'", '"'):
        inner = t[1:-1]
        return inner.replace("\\n", "\n").replace('\\"', '"') if t[0] == '"' else inner.replace("''", "'")
    low = t.lower()
    if low in ("true", "yes", "on"):
        return True
    if low in ("false", "no", "off"):
        return False
    if low in ("null", "~"):
        return None
    if re.fullmatch(r"[-+]?\d+", t):
        return int(t)
    if re.fullmatch(r"[-+]?(\d+\.\d*|\.\d+|\d+)([eE][-+]?\d+)?", t):
        return float(t)
    return t


def _parse_block(lines: list[tuple[int, str]], pos: int, indent: int) -> tuple[Any, int]:
    if pos >= len(lines):
        return None, pos
    is_list = lines[pos][1].startswith("- ") or lines[pos][1] == "-"
    container: Any = [] if is_list else {}
    while pos < len(lines):
        ind, text = lines[pos]
        if ind < indent:
            break
        if ind > indent:
            raise ConfigError(f"unexpected indentation: {text!r}")
        if is_list:
            if not (text.startswith("- ") or text == "-"):
                break
            item = text[1:].strip()
            pos += 1
            if item == "":
                value, pos = _parse_block(lines, pos, lines[pos][0]) if pos < len(lines) and lines[pos][0] > ind else (None, pos)
                container.append(value)
                continue
            kv = _split_key(item) if not item.startswith(("{", "[")) else None
            if kv is None:
                container.append(_scalar(item))
                continue
            # "- key: value" starts a mapping whose further keys are indented by 2 (column of the key)
            child_indent = ind + 2
            synthetic = [(child_indent, item)]
            end = pos
            while end < len(lines) and lines[end][0] >= child_indent:
                end += 1
            value, _ = _parse_block(synthetic + lines[pos:end], 0, child_indent)
            container.append(value)
            pos = end
        else:
            kv = _split_key(text)
            if kv is None:
                raise ConfigError(f"expected 'key: value': {text!r}")
            key, rest = kv
            pos += 1
            if rest == "":
                if pos < len(lines) and (lines[pos][0] > ind or (lines[pos][0] == ind and lines[pos][1].startswith("- "))):
                    value, pos = _parse_block(lines, pos, lines[pos][0])
                else:
                    value = None
            else:
                value = _scalar(rest)
            container[str(key)] = value
    return container, pos


def parse_yaml(text: str) -> Any:
    try:
        import yaml  # type: ignore

        return yaml.safe_load(text)
    except ImportError:
        pass
    lines = []
    for raw in text.splitlines():
        if raw.strip() in ("---", "..."):
            continue
        stripped = _strip_comment(raw)
        if not stripped.strip():
            continue
        lines.append((len(stripped) - len(stripped.lstrip(" ")), stripped.strip()))
    if not lines:
        return {}
    value, _ = _parse_block(lines, 0, lines[0][0])
    return value


# --------------------------------------------------------------------------------------------- load


def _read_source(path: str | None) -> str:
    b64 = os.environ.get("UMBRA_CONFIG_B64", "").strip()
    if b64:
        return base64.b64decode(b64).decode("utf-8")
    candidates = [p for p in (path, os.environ.get("UMBRA_CONFIG_PATH"), "config/umbra.config.yaml") if p]
    for p in candidates:
        if os.path.isfile(p):
            with open(p, encoding="utf-8") as fh:
                return fh.read()
    raise ConfigError(f"no configuration found (UMBRA_CONFIG_B64 unset, tried: {', '.join(candidates)})")


def _as_list(value: Any) -> list[str]:
    if value is None:
        return []
    if isinstance(value, str):
        return [v.strip() for v in value.split(",") if v.strip()]
    return [str(v) for v in value]


def build_config(raw: dict[str, Any]) -> DispatcherConfig:
    if not isinstance(raw, dict):
        raise ConfigError("configuration root must be a mapping")
    d = raw.get("dispatcher") or {}
    timeout = float(d.get("default_timeout_seconds") or DEFAULT_TIMEOUT_SECONDS)
    retries = int(d.get("default_retries") if d.get("default_retries") is not None else DEFAULT_RETRIES)
    conc = int(d.get("default_max_concurrency") or DEFAULT_MAX_CONCURRENCY)
    production = raw.get("production") or {}

    candidates: list[Candidate] = []
    seen: set[str] = set()
    for i, c in enumerate(raw.get("candidates") or []):
        if not isinstance(c, dict) or not c.get("id"):
            raise ConfigError(f"candidates[{i}] must be a mapping with an 'id'")
        cid = str(c["id"])
        if cid in seen:
            raise ConfigError(f"duplicate candidate id: {cid}")
        seen.add(cid)
        ctype = str(c.get("type") or "foundry")
        if ctype not in PROVIDER_TYPES:
            raise ConfigError(f"candidate {cid}: unsupported type {ctype!r} ({', '.join(PROVIDER_TYPES)})")
        deployment = str(c.get("deployment_name") or "")
        model = str(c.get("model") or "")
        uses_foundry = uses_foundry_endpoint(ctype, c.get("base_url"))
        if uses_foundry:
            model = deployment or model or str(c.get("model_name") or "")
        elif not model:
            model = str(c.get("model_name") or deployment or "")
        if not model and ctype != "mock":
            raise ConfigError(f"candidate {cid}: 'model' (or deployment_name for Foundry types) is required")
        if ctype == "external" and not c.get("base_url"):
            raise ConfigError(f"candidate {cid}: 'base_url' is required for type external")

        auth = c.get("auth")
        if auth is None:
            auth = "managed_identity" if uses_foundry else "key"

        candidates.append(
            Candidate(
                id=cid,
                type=ctype,
                model=model or cid,
                enabled=bool(c.get("enabled", True)),
                display_name=str(c.get("display_name") or cid),
                timeout_seconds=float(c.get("timeout_seconds") or timeout),
                retries=int(c["retries"]) if c.get("retries") is not None else retries,
                max_concurrency=max(1, int(c.get("max_concurrency") or conc)),
                min_max_tokens=int(c.get("min_max_tokens") or 0),
                drop_params=_as_list(c.get("drop_params")),
                request_overrides=dict(c.get("request_overrides") or {}),
                base_url=str(c.get("base_url") or "").rstrip("/"),
                api_key_secret=str(c.get("api_key_secret") or ""),
                foundry_account_name=str(c.get("foundry_account_name") or production.get("foundry_account_name") or ""),
                deployment_name=deployment,
                auth=auth,
                raw=c,
            )
        )

    capture = raw.get("capture") or {}
    return DispatcherConfig(
        raw=raw,
        candidates=candidates,
        stream=bool(d.get("stream", False)),
        default_timeout_seconds=timeout,
        default_retries=retries,
        default_max_concurrency=conc,
        results_store=str(capture.get("results_store") or "blob"),
    )


def load_config(path: str | None = None) -> DispatcherConfig:
    text = _read_source(path)
    stripped = text.lstrip()
    raw = json.loads(text) if stripped.startswith("{") else parse_yaml(text)
    return build_config(raw or {})
