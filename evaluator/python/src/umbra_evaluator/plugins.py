"""Custom metric plugins (SPEC §9).

A plugin is any class with an ``id`` attribute, a ``scope`` attribute (only "call" is supported) and a
``compute(ctx) -> dict[str, float | int | bool | str | None]`` method. Results are stored under
``cases[].calls[].<cell>.metrics.custom.<id>``.
"""
from __future__ import annotations

import importlib
import importlib.util
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Protocol, runtime_checkable

from .canonical import DP_SCORE, rnd

ENTRY_POINT_GROUP = "umbra.metrics"


@dataclass
class MetricContext:
    case_id: str
    category: str
    correlation_id: str
    repetition: int
    model_id: str
    role: str
    status: int
    ok: bool
    answer: str
    tool_calls: list[dict]
    production_answer: str | None
    expected: dict | None
    request: dict | None
    latency_ms: float | None
    tokens_in: int | None
    tokens_out: int | None
    metrics: dict[str, Any] = field(default_factory=dict)


@runtime_checkable
class Metric(Protocol):
    id: str
    scope: str

    def compute(self, ctx: MetricContext) -> dict[str, Any]: ...


def _load_spec(spec: str) -> Any:
    mod_name, _, cls_name = spec.rpartition(":")
    if not mod_name or not cls_name:
        raise ValueError(f"plugin spec must be 'module:Class' or 'path/file.py:Class', got {spec!r}")
    if mod_name.endswith(".py") or "/" in mod_name or "\\" in mod_name:
        path = Path(mod_name).resolve()
        name = "umbra_plugin_" + path.stem
        s = importlib.util.spec_from_file_location(name, path)
        if s is None or s.loader is None:
            raise ImportError(f"cannot load plugin file {path}")
        module = importlib.util.module_from_spec(s)
        sys.modules[name] = module
        s.loader.exec_module(module)
    else:
        module = importlib.import_module(mod_name)
    cls = getattr(module, cls_name)
    return cls() if isinstance(cls, type) else cls


def load_plugins(specs: list[str], use_entry_points: bool = True) -> list[Any]:
    plugins: list[Any] = []
    seen: set[str] = set()
    for spec in specs:
        p = _load_spec(spec)
        if p.id not in seen:
            seen.add(p.id)
            plugins.append(p)
    if use_entry_points:
        try:
            from importlib.metadata import entry_points
            eps = sorted(entry_points(group=ENTRY_POINT_GROUP), key=lambda e: e.name)
        except Exception:  # pragma: no cover
            eps = []
        for ep in eps:
            obj = ep.load()
            p = obj() if isinstance(obj, type) else obj
            if p.id not in seen:
                seen.add(p.id)
                plugins.append(p)
    for p in plugins:
        if getattr(p, "scope", "call") != "call":
            raise ValueError(f"plugin {p.id}: only scope 'call' is supported")
    return sorted(plugins, key=lambda p: p.id)


def run_plugins(plugins: list[Any], ctx: MetricContext) -> dict[str, dict]:
    out: dict[str, dict] = {}
    for p in plugins:
        try:
            res = p.compute(ctx) or {}
        except Exception as e:  # a broken plugin must not break the run
            res = {"error": f"{type(e).__name__}: {e}"}
        clean: dict[str, Any] = {}
        for k, v in res.items():
            if isinstance(v, float):
                clean[str(k)] = rnd(v, DP_SCORE)
            elif v is None or isinstance(v, (bool, int, str)):
                clean[str(k)] = v
            else:
                clean[str(k)] = str(v)
        out[p.id] = clean
    return out
