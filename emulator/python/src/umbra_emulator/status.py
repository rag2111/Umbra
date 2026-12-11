"""Thread-safe progress state shared by the CLI and the mini web UI (/status JSON)."""
from __future__ import annotations

import threading
import time


def _pct(values: list[float], p: float) -> float | None:
    if not values:
        return None
    v = sorted(values)
    k = (len(v) - 1) * p / 100.0
    f = int(k)
    c = min(f + 1, len(v) - 1)
    return round(v[f] + (v[c] - v[f]) * (k - f), 1)


class Status:
    def __init__(self):
        self.lock = threading.Lock()
        self.mode = "idle"
        self.total = 0
        self.models: dict[str, dict] = {}
        self.started = None
        self.finished = None
        self.output = None

    def start(self, mode: str, total: int, models: list[str]) -> None:
        with self.lock:
            self.mode = mode
            self.total = total
            self.started = time.time()
            self.finished = None
            self.models = {m: {"done": 0, "ok": 0, "errors": 0, "latencies": []} for m in models}

    def record(self, model: str, ok: bool, latency_ms: float | None) -> None:
        with self.lock:
            m = self.models.setdefault(model, {"done": 0, "ok": 0, "errors": 0, "latencies": []})
            m["done"] += 1
            m["ok" if ok else "errors"] += 1
            if latency_ms is not None:
                m["latencies"].append(float(latency_ms))

    def finish(self, output: str | None = None) -> None:
        with self.lock:
            self.finished = time.time()
            self.output = output

    def snapshot(self) -> dict:
        with self.lock:
            models = {}
            for k, m in self.models.items():
                lat = m["latencies"]
                models[k] = {"done": m["done"], "ok": m["ok"], "errors": m["errors"],
                             "p50": _pct(lat, 50), "p95": _pct(lat, 95), "recent": [round(x, 1) for x in lat[-60:]]}
            done = sum(m["done"] for m in self.models.values())
            return {"mode": self.mode, "total": self.total, "done": done, "models": models,
                    "elapsed_s": round((self.finished or time.time()) - self.started, 1) if self.started else 0,
                    "finished": self.finished is not None, "output": self.output}
