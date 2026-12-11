"""Command line: run | scoreboard | validate."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from . import __version__
from .config import load_config
from .engine import Evaluator, RunOptions, default_run_id
from .jsonschema_lite import validate as schema_validate
from .output import SCHEMA_REL, console_table, find_repo_file, results_csv, results_text, write_scoreboard


def _parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="umbra-evaluator", description="UMBRA evaluator (Python)")
    p.add_argument("--version", action="version", version=f"umbra-evaluator {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    r = sub.add_parser("run", help="evaluate captures and write results.json, results.csv and scoreboard.html")
    r.add_argument("--config", default="config/umbra.config.yaml")
    r.add_argument("--input", required=True, help="file, directory, blob://container/prefix or cosmos://db/container")
    r.add_argument("--out", help="output directory (default <evaluation.output_dir>/<run-id>)")
    r.add_argument("--rubric", help="rubric YAML (default judge.rubric from the config)")
    r.add_argument("--run-id")
    r.add_argument("--dataset", help="dataset JSONL joined by case id")
    r.add_argument("--mock-judge", action="store_true", help="deterministic heuristic judge, no network")
    r.add_argument("--workers", type=int, help="parallel judge calls")
    r.add_argument("--limit", type=int, help="evaluate only the first N cases")
    r.add_argument("--rejudge", action="store_true", help="ignore and rebuild <out>/judge-cache.jsonl")
    r.add_argument("--monthly-requests", type=int, help="projected monthly request volume")
    r.add_argument("--plugin", action="append", default=[], help="custom metric 'module:Class' or 'file.py:Class'")
    r.add_argument("--no-entry-points", action="store_true", help="do not load 'umbra.metrics' entry-point plugins")
    r.add_argument("--no-html", action="store_true")
    r.add_argument("--quiet", action="store_true", help="no console leaderboard")

    s = sub.add_parser("scoreboard", help="re-render scoreboard.html from results.json")
    s.add_argument("--results", required=True)
    s.add_argument("--out", help="output HTML (default: next to results.json)")

    v = sub.add_parser("validate", help="validate results.json against evaluator/schema/results.schema.json")
    v.add_argument("--results", required=True)
    v.add_argument("--schema")
    return p


def cmd_run(a) -> int:
    cfg = load_config(a.config)
    run_id = a.run_id or default_run_id()
    out = Path(a.out) if a.out else cfg.resolve(str(cfg.evaluation.get("output_dir") or "results")) / run_id
    out.mkdir(parents=True, exist_ok=True)
    opts = RunOptions(input=a.input, out=out, rubric=a.rubric, run_id=run_id, dataset=a.dataset,
                      mock_judge=a.mock_judge, workers=a.workers, limit=a.limit, rejudge=a.rejudge,
                      monthly_requests=a.monthly_requests, plugins=a.plugin, entry_points=not a.no_entry_points)
    doc = Evaluator(cfg, opts).run()
    text = results_text(doc)
    (out / "results.json").write_bytes(text.encode("utf-8"))
    (out / "results.csv").write_bytes(results_csv(doc).encode("utf-8"))
    if not a.no_html:
        write_scoreboard(text, out / "scoreboard.html", hints=[cfg.root])
    if not a.quiet:
        print(console_table(doc))
    print(f"[umbra] wrote {out / 'results.json'}" + ("" if a.no_html else f" and {out / 'scoreboard.html'}"), file=sys.stderr)
    return 0


def cmd_scoreboard(a) -> int:
    rp = Path(a.results)
    text = rp.read_text(encoding="utf-8")
    out = Path(a.out) if a.out else rp.parent / "scoreboard.html"
    write_scoreboard(text, out, hints=[rp.parent])
    print(f"[umbra] wrote {out}", file=sys.stderr)
    return 0


def load_results_schema(explicit: str | None, hint: Path) -> dict:
    p = Path(explicit) if explicit else find_repo_file(SCHEMA_REL, "UMBRA_RESULTS_SCHEMA", [hint])
    if p is None or not p.exists():
        raise FileNotFoundError("evaluator/schema/results.schema.json not found (use --schema)")
    return json.loads(p.read_text(encoding="utf-8"))


def cmd_validate(a) -> int:
    rp = Path(a.results)
    doc = json.loads(rp.read_text(encoding="utf-8"))
    errs = schema_validate(doc, load_results_schema(a.schema, rp.parent))
    if errs:
        for e in errs[:50]:
            print("x " + e)
        print(f"{len(errs)} schema error(s)")
        return 1
    print(f"ok: {rp} is a valid umbra-results/v1 document")
    return 0


def main(argv: list[str] | None = None) -> int:
    a = _parser().parse_args(argv)
    try:
        return {"run": cmd_run, "scoreboard": cmd_scoreboard, "validate": cmd_validate}[a.cmd](a)
    except (FileNotFoundError, RuntimeError, ValueError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
