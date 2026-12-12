import ast
import asyncio
import io
import json
import os
import shutil
import unittest
from contextlib import redirect_stdout
from unittest import mock

from tests.helpers import EXAMPLE_CONFIG, HERE, PKG_ROOT, load_schema, production_event, schema_errors
from umbra_dispatcher.__main__ import main as cli_main
from umbra_dispatcher.config import ConfigError, build_config, load_config
from umbra_dispatcher.dispatch import Dispatcher
from umbra_dispatcher.handler import apim_candidate_record, candidate_request_id, process_event, process_events
from umbra_dispatcher.store import blob_path

WORK = os.path.join(HERE, "_work_fanout")


def apim_candidate_event(correlation_id="corr-1", model_id="foundry-mini", **overrides):
    """A role=candidate record as fragment-umbra-capture-log.xml emits it for the umbra-candidates API."""
    rec = {
        "schema": "umbra-capture/v1",
        "role": "candidate",
        "correlation_id": correlation_id,
        "request_id": "apim-req-77",
        "case_id": "case-001",
        "timestamp": "2026-12-11T10:00:01.0000000Z",
        "gateway": "apim-contoso",
        "api": "umbra-candidates",
        "operation": "chat-completions",
        "model_id": model_id,
        "model": "gpt-4.1-mini",
        "provider_type": "foundry",
        "client_app": "",
        "status": 200,
        "stream": False,
        "latency": {"total_ms": 640.2, "gateway_ms": 655.0, "ttft_ms": None},
        "usage": {"prompt_tokens": 30, "completion_tokens": 9},
        "request": None,
        "request_truncated": False,
        "response": {"model": "gpt-4.1-mini", "content": "Tomorrow.", "tool_calls": None, "finish_reason": "stop"},
        "error": None,
    }
    rec.update(overrides)
    return rec


class RecordingStore:
    def __init__(self, fail=False):
        self.calls, self.fail = [], fail

    def write(self, correlation_id, records, per_record=False):
        if self.fail:
            raise IOError("storage unavailable")
        self.calls.append((correlation_id, [r["model_id"] for r in records], per_record))


class NoFanOutDispatcher(Dispatcher):
    async def fan_out(self, *a, **k):  # pragma: no cover - must never be called in apim-fanout mode
        raise AssertionError("dispatcher must not fan out in apim-fanout mode")


class ShadowModeTests(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(os.environ, {}, clear=False)
        self._env.start()
        for k in ("UMBRA_SHADOW_MODE", "UMBRA_CONFIG_B64"):
            os.environ.pop(k, None)
        self.schema = load_schema()

    def tearDown(self):
        self._env.stop()
        shutil.rmtree(WORK, ignore_errors=True)

    def _fanout_cfg(self):
        cfg = load_config(EXAMPLE_CONFIG)
        os.environ["UMBRA_SHADOW_MODE"] = "apim-fanout"
        return cfg

    def test_mode_resolution(self):
        cfg = load_config(EXAMPLE_CONFIG)
        self.assertEqual(cfg.shadow_mode, "eventhub")  # example config: apim.shadow.mode = eventhub
        self.assertTrue(cfg.fans_out)
        cfg2 = build_config({"apim": {"shadow": {"mode": "apim-fanout"}}, "candidates": []})
        self.assertEqual(cfg2.shadow_mode, "apim-fanout")
        self.assertFalse(cfg2.fans_out)
        os.environ["UMBRA_SHADOW_MODE"] = "APIM-FANOUT"
        self.assertFalse(cfg.fans_out, "env var wins over config")
        os.environ["UMBRA_SHADOW_MODE"] = "eventhub"
        self.assertTrue(cfg2.fans_out, "env var wins over config")
        os.environ["UMBRA_SHADOW_MODE"] = "bogus"
        with self.assertRaises(ConfigError):
            _ = cfg.shadow_mode
        os.environ.pop("UMBRA_SHADOW_MODE")
        self.assertEqual(build_config({"candidates": []}).shadow_mode, "eventhub", "default")

    def test_apim_fanout_persists_without_calling_candidates(self):
        cfg = self._fanout_cfg()
        store, d = RecordingStore(), NoFanOutDispatcher(mock=True)
        events = [
            json.dumps(production_event()).encode(),
            json.dumps(apim_candidate_event()).encode(),
            apim_candidate_event(model_id="fw-llama", request_id=None, status="429", usage="n/a", error={"code": 429}),
            {"role": "weird", "correlation_id": "x"},
        ]
        out = asyncio.run(process_events(events, cfg, d, store))
        self.assertEqual([[r["model_id"] for r in o] for o in out], [["production"], ["foundry-mini"], ["fw-llama"], []])
        self.assertEqual(store.calls, [("corr-1", ["production"], True), ("corr-1", ["foundry-mini"], True), ("corr-1", ["fw-llama"], True)])
        for o in out[:3]:
            self.assertEqual(schema_errors(o[0], self.schema), [], o[0])
            self.assertEqual(o[0]["schema"], "umbra-capture/v1")
        prod, ok, bad = out[0][0], out[1][0], out[2][0]
        self.assertIsInstance(prod["request"], str, "production request kept for the evaluator")
        self.assertEqual(ok["request_id"], "apim-req-77")
        self.assertEqual(ok["attempts"], 1)
        self.assertIsNone(ok["request"])
        self.assertEqual(bad["request_id"], candidate_request_id("corr-1", "fw-llama"))
        self.assertEqual(bad["status"], 429)
        self.assertIsNone(bad["usage"])
        self.assertEqual(json.loads(bad["error"]), {"code": 429})

    def test_apim_candidate_record_fills_required_keys(self):
        rec = apim_candidate_record({"role": "candidate", "correlation_id": "c", "model_id": "m", "status": None})
        self.assertEqual(schema_errors(rec, self.schema), [])
        self.assertEqual(rec["status"], 0)
        self.assertEqual(rec["latency"], {"total_ms": None, "ttft_ms": None, "gateway_ms": None})

    def test_eventhub_mode_still_skips_candidate_records(self):
        cfg = load_config(EXAMPLE_CONFIG)
        out = asyncio.run(process_event(apim_candidate_event(), cfg, Dispatcher(mock=True), RecordingStore()))
        self.assertEqual(out, [])

    def test_eventhub_mode_writes_one_group_per_correlation(self):
        cfg, store = load_config(EXAMPLE_CONFIG), RecordingStore()
        asyncio.run(process_event(production_event(), cfg, Dispatcher(mock=True), store))
        self.assertEqual(store.calls, [("corr-1", ["production", "foundry-mini", "fw-deepseek", "bt-glm", "ft-mini", "fw-llama", "bt-qwen", "vllm-onprem"], False)])

    def test_per_record_blob_paths_do_not_collide(self):
        recs = [apim_candidate_event()]
        self.assertEqual(blob_path("corr-1", recs, "foundry-mini"), "captures/2026/12/11/corr-1.foundry-mini.jsonl")
        self.assertNotEqual(blob_path("corr-1", recs, "production"), blob_path("corr-1", recs, "foundry-mini"))

    def test_store_failure_raises_only_when_requested(self):
        cfg = self._fanout_cfg()
        events = [production_event(), apim_candidate_event()]
        out = asyncio.run(process_events(events, cfg, Dispatcher(mock=True), RecordingStore(fail=True)))
        self.assertEqual(out, [[], []])
        with self.assertRaises(IOError):
            asyncio.run(process_events(events, cfg, Dispatcher(mock=True), RecordingStore(fail=True), raise_errors=True))

    def test_cli_replay_always_fans_out(self):
        os.environ["UMBRA_SHADOW_MODE"] = "apim-fanout"
        os.makedirs(WORK, exist_ok=True)
        inp, out = os.path.join(WORK, "in.jsonl"), os.path.join(WORK, "out.jsonl")
        with open(inp, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(production_event()) + "\n")
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli_main(["replay", "--input", inp, "--config", EXAMPLE_CONFIG, "--out", out, "--mock", "--candidates", "fw-llama"]), 0)
        with open(out, encoding="utf-8") as fh:
            self.assertEqual([json.loads(line)["model_id"] for line in fh], ["production", "fw-llama"])


class FunctionAppTests(unittest.TestCase):
    """azure-functions is not needed: inspect the source for the retry policy and the re-raise."""

    def test_retry_decorator_and_reraise(self):
        with open(os.path.join(PKG_ROOT, "function_app.py"), encoding="utf-8") as fh:
            tree = ast.parse(fh.read())
        fn = next(n for n in tree.body if isinstance(n, ast.AsyncFunctionDef) and n.name == "umbra_shadow_dispatcher")
        retry = next(d for d in fn.decorator_list if isinstance(d, ast.Call) and getattr(d.func, "attr", "") == "retry")
        kwargs = {k.arg: ast.literal_eval(k.value) for k in retry.keywords}
        self.assertIn(kwargs["strategy"], ("exponential_backoff", "fixed_delay"))
        self.assertEqual(int(kwargs["max_retry_count"]), 3)
        self.assertTrue(any(isinstance(n, ast.Raise) and n.exc is None for n in ast.walk(fn)), "must re-raise")
        calls = [n for n in ast.walk(fn) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "process_events"]
        self.assertTrue(any(k.arg == "raise_errors" and k.value.value is True for c in calls for k in c.keywords))


if __name__ == "__main__":
    unittest.main()
