"""Shared test paths; makes `src/` importable when tests are run without PYTHONPATH (pytest or unittest)."""
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PKG = HERE.parent
ROOT = PKG.parents[1]
SRC = PKG / "src"
EMU_SRC = ROOT / "emulator" / "python" / "src"
for p in (SRC, EMU_SRC):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

CONFIG = ROOT / "config" / "umbra.config.yaml"
DATASET = ROOT / "datasets" / "contoso-customer-support" / "cases.jsonl"
RESULTS_SCHEMA = ROOT / "evaluator" / "schema" / "results.schema.json"
CAPTURE_SCHEMA = ROOT / "evaluator" / "schema" / "capture.schema.json"
SCRATCH = ROOT / "results" / "_test"
