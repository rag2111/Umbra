"""CLI: replay captured production records locally.

    python -m umbra_dispatcher replay --input captured.jsonl --config config/umbra.config.yaml \
        --out results.jsonl [--candidates id1,id2] [--mock] [--stream] [--concurrency 16]
"""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import sys
from typing import Any

from .config import ConfigError, load_config
from .dispatch import Dispatcher
from .handler import process_event
from .store import LocalStore


def _read_jsonl(path: str) -> list[dict[str, Any]]:
    records = []
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, start=1):
            line = line.strip()
            if not line:
                continue
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError as exc:
                raise SystemExit(f"{path}:{n}: invalid JSON: {exc}")
    return records


async def replay(args: argparse.Namespace) -> int:
    cfg = load_config(args.config)
    cfg.mode_override = "eventhub"  # a replay always fans out, whatever UMBRA_SHADOW_MODE says
    if args.stream:
        cfg.stream = True
    only = [c.strip() for c in args.candidates.split(",") if c.strip()] if args.candidates else None
    candidates = cfg.enabled_candidates(only)
    records = [r for r in _read_jsonl(args.input) if r.get("role", "production") == "production"]
    if os.path.exists(args.out) and not args.append:
        os.remove(args.out)
    store = LocalStore(args.out)
    dispatcher = Dispatcher(stream=cfg.stream, mock=args.mock)
    gate = asyncio.Semaphore(max(1, args.concurrency))
    stats = {"production": 0, "candidate_ok": 0, "candidate_failed": 0}

    async def one(rec: dict[str, Any]) -> None:
        async with gate:
            out = await process_event(rec, cfg, dispatcher, store, only)
        for r in out:
            if r["role"] == "production":
                stats["production"] += 1
            elif 200 <= r["status"] < 300:
                stats["candidate_ok"] += 1
            else:
                stats["candidate_failed"] += 1

    try:
        await asyncio.gather(*(one(r) for r in records))
    finally:
        await dispatcher.aclose()
    print(
        f"replayed {stats['production']} production record(s) to {len(candidates)} candidate(s) "
        f"[{', '.join(c.id for c in candidates)}]: {stats['candidate_ok']} ok, {stats['candidate_failed']} failed -> {args.out}"
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="umbra_dispatcher", description="UMBRA Shadow Dispatcher")
    sub = parser.add_subparsers(dest="command", required=True)
    rp = sub.add_parser("replay", help="replay production records from a JSONL file to the candidates")
    rp.add_argument("--input", required=True, help="JSONL with umbra-request/v1 or umbra-capture/v1 production records")
    rp.add_argument("--config", default=None, help="umbra.config.yaml (default: UMBRA_CONFIG_B64 / config/umbra.config.yaml)")
    rp.add_argument("--out", default="results.jsonl", help="output JSONL (production + candidate umbra-capture/v1 records)")
    rp.add_argument("--candidates", default="", help="comma-separated candidate ids (default: all enabled)")
    rp.add_argument("--mock", action="store_true", help="use the built-in deterministic mock provider (no network)")
    rp.add_argument("--stream", action="store_true", help="call candidates with stream=true (measures TTFT)")
    rp.add_argument("--concurrency", type=int, default=16, help="production records processed in parallel")
    rp.add_argument("--append", action="store_true", help="append to --out instead of overwriting")
    rp.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.WARNING, format="%(levelname)s %(name)s: %(message)s")
    try:
        return asyncio.run(replay(args))
    except ConfigError as exc:
        print(f"config error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
