"""umbra-emulator CLI: run | dry-run | convert."""
from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

from . import __version__
from .common import load_config, load_dataset, sim_models
from .status import Status

DEFAULT_DATASET = "datasets/contoso-customer-support/cases.jsonl"


def _jitter(s: str) -> tuple[int, int]:
    if "-" in s:
        a, b = s.split("-", 1)
        return int(a), int(b)
    return 0, int(s)


def _parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="umbra-emulator", description="UMBRA traffic emulator (Python)")
    p.add_argument("--version", action="version", version=f"umbra-emulator {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    r = sub.add_parser("run", help="replay a dataset through APIM (or production directly)")
    r.add_argument("--config", default="config/umbra.config.yaml")
    r.add_argument("--dataset", default=DEFAULT_DATASET)
    r.add_argument("--endpoint", help="APIM base URL including the API path, e.g. https://apim.azure-api.net/umbra/openai")
    r.add_argument("--api-key-env", default="UMBRA_API_KEY", help="env var holding the APIM subscription key")
    r.add_argument("--direct", action="store_true", help="call production Foundry directly (keyless az token)")
    r.add_argument("--concurrency", type=int, default=4)
    r.add_argument("--rate", type=float, help="max requests per second")
    r.add_argument("--repeat", type=int, default=1)
    r.add_argument("--jitter-ms", default="0", help="random delay before each request, 'max' or 'min-max' (e.g. 0-800)")
    r.add_argument("--limit", type=int)
    r.add_argument("--token-limit-param", choices=["max_tokens", "max_completion_tokens"], default="max_tokens")
    r.add_argument("--api-version")
    r.add_argument("--timeout", type=float, default=120.0)
    r.add_argument("--out", default="results/emulator", help="directory for the run log")
    r.add_argument("--ui", action="store_true")
    r.add_argument("--port", type=int, default=8765)

    d = sub.add_parser("dry-run", help="simulate production + every enabled candidate offline (no Azure)")
    d.add_argument("--config", default="config/umbra.config.yaml")
    d.add_argument("--dataset", default=DEFAULT_DATASET)
    d.add_argument("--out", default="captures/dry-run/captures.jsonl")
    d.add_argument("--seed", type=int, default=42)
    d.add_argument("--repeat", type=int, default=1)
    d.add_argument("--limit", type=int)
    d.add_argument("--ui", action="store_true")
    d.add_argument("--port", type=int, default=8765)

    c = sub.add_parser("convert", help="CSV / chat-log JSONL -> UMBRA dataset JSONL")
    c.add_argument("input")
    c.add_argument("output")
    return p


def cmd_dry_run(a) -> int:
    from .dryrun import record_line, simulate

    cfg = load_config(a.config)
    cases = load_dataset(a.dataset)
    if a.limit:
        cases = cases[: a.limit]
    models = sim_models(cfg)
    status = Status()
    srv = None
    if a.ui:
        from .ui import serve
        srv = serve(status, a.port)
    status.start("dry-run", len(cases) * a.repeat * len(models), [m.model_id for m in models])

    def on_rec(rec):
        status.record(rec["model_id"], 200 <= rec["status"] < 300, (rec.get("latency") or {}).get("total_ms"))

    records = simulate(cfg, models, cases, seed=a.seed, repeat=a.repeat, on_record=on_rec)
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(("".join(record_line(r) + "\n" for r in records)).encode("utf-8"))
    status.finish(str(out))
    snap = status.snapshot()
    print(f"[emulator] dry-run: {len(cases)} cases x {a.repeat} repeat x {len(models)} models = {len(records)} records -> {out}")
    for mid, m in snap["models"].items():
        print(f"  {mid:<16} ok {m['ok']:>4}  errors {m['errors']:>3}  p50 {m['p50']} ms  p95 {m['p95']} ms")
    if srv:
        print("[emulator] UI still running - press Ctrl+C to exit")
        try:
            while True:
                time.sleep(1)
        except KeyboardInterrupt:
            srv.shutdown()
    return 0


def cmd_run(a) -> int:
    from .runner import run_live

    cfg = load_config(a.config)
    cases = load_dataset(a.dataset)
    status = Status()
    srv = None
    if a.ui:
        from .ui import serve
        srv = serve(status, a.port)
    run_live(cfg, cases, endpoint=a.endpoint, api_key_env=a.api_key_env, direct=a.direct, concurrency=a.concurrency,
             rate=a.rate, repeat=a.repeat, jitter_ms=_jitter(a.jitter_ms), limit=a.limit,
             token_param=a.token_limit_param, api_version=a.api_version, out_dir=Path(a.out), status=status,
             timeout=a.timeout)
    if srv:
        srv.shutdown()
    return 0


def cmd_convert(a) -> int:
    from .convert import convert

    n = convert(Path(a.input), Path(a.output))
    print(f"[emulator] converted {n} cases -> {a.output}")
    return 0


def main(argv: list[str] | None = None) -> int:
    a = _parser().parse_args(argv)
    try:
        return {"run": cmd_run, "dry-run": cmd_dry_run, "convert": cmd_convert}[a.cmd](a)
    except (FileNotFoundError, RuntimeError, ValueError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
