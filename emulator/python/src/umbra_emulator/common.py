"""Config / dataset helpers shared by the emulator commands."""
from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .yamlmini import load_yaml_text

DEFAULT_PROFILE = {"quality": 0.85, "latency_ms": 600.0, "tokens_per_second": 100.0, "error_rate": 0.01}


@dataclass
class SimModel:
    model_id: str
    role: str
    model: str
    provider_type: str
    profile: dict


def load_config(path: str | Path) -> dict:
    return load_yaml_text(Path(path).read_text(encoding="utf-8")) or {}


def _profile(d: dict | None) -> dict:
    p = dict(DEFAULT_PROFILE)
    for k, v in (d or {}).items():
        if k in p and v is not None:
            p[k] = float(v)
    return p


def sim_models(cfg: dict) -> list[SimModel]:
    prod = cfg.get("production") or {}
    out = [SimModel("production", "production",
                    str(prod.get("model_name") or prod.get("deployment_name") or "production"),
                    "external" if prod.get("type") == "external" else "foundry", _profile(prod.get("dry_run")))]
    for c in cfg.get("candidates") or []:
        if c.get("enabled", True) is False:
            continue
        out.append(SimModel(str(c["id"]), "candidate",
                            str(c.get("model_name") or c.get("model") or c.get("deployment_name") or c["id"]),
                            str(c.get("type") or "selfhosted"), _profile(c.get("dry_run"))))
    return out


def load_dataset(path: str | Path) -> list[dict]:
    cases = []
    for line in Path(path).read_text(encoding="utf-8").lstrip("\ufeff").splitlines():
        line = line.strip()
        if line:
            cases.append(json.loads(line))
    return cases


def compact(obj: Any) -> str:
    """Compact JSON with sorted keys and plain numbers (same rules as the evaluator, SPEC §2.3)."""
    if obj is None:
        return "null"
    if obj is True:
        return "true"
    if obj is False:
        return "false"
    if isinstance(obj, int):
        return str(obj)
    if isinstance(obj, float):
        from decimal import Decimal
        if obj == 0:
            return "0"
        s = format(Decimal(repr(obj)), "f")
        if "." in s:
            s = s.rstrip("0").rstrip(".")
        return s
    if isinstance(obj, str):
        return json.dumps(obj, ensure_ascii=False)
    if isinstance(obj, dict):
        return "{" + ",".join(json.dumps(str(k), ensure_ascii=False) + ":" + compact(obj[k]) for k in sorted(obj)) + "}"
    if isinstance(obj, (list, tuple)):
        return "[" + ",".join(compact(v) for v in obj) + "]"
    raise TypeError(type(obj).__name__)


def request_body(case: dict, model: str | None = None, token_param: str = "max_tokens") -> dict:
    body: dict[str, Any] = {}
    if model:
        body["model"] = model
    body["messages"] = case.get("messages") or []
    if case.get("max_tokens") is not None:
        body[token_param] = case["max_tokens"]
    if case.get("tools"):
        body["tools"] = case["tools"]
    if case.get("response_format"):
        body["response_format"] = case["response_format"]
    return body
