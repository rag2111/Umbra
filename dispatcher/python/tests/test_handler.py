import asyncio
import io
import json
import os
import shutil
import unittest
from contextlib import redirect_stdout

from tests.helpers import EXAMPLE_CONFIG, HERE, load_schema, production_event, schema_errors
from umbra_dispatcher.__main__ import main as cli_main
from umbra_dispatcher.config import load_config
from umbra_dispatcher.dispatch import CallResult, Dispatcher
from umbra_dispatcher.handler import candidate_record, candidate_request_id, process_event, production_record
from umbra_dispatcher.store import LocalStore, blob_path, table_entity, table_record

WORK = os.path.join(HERE, "_work")


class RecordShapeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.schema = load_schema()
        os.environ.pop("UMBRA_CONFIG_B64", None)
        cls.cfg = load_config(EXAMPLE_CONFIG)

    def assertValid(self, rec):
        errors = schema_errors(rec, self.schema)
        self.assertEqual(errors, [], errors)

    def test_schema_checker_catches_errors(self):
        self.assertTrue(schema_errors({"schema": "x"}, self.schema))
        self.assertTrue(schema_errors({**production_record(production_event()), "status": "200"}, self.schema))

    def test_production_record(self):
        prod = production_record(production_event())
        self.assertValid(prod)
        self.assertEqual(prod["schema"], "umbra-capture/v1")
        self.assertEqual(prod["model_id"], "production")
        self.assertEqual(prod["request_id"], "req-corr-1")
        self.assertIsInstance(prod["request"], str)

    def test_candidate_records_success_and_failure(self):
        prod = production_record(production_event())
        ok = CallResult(status=200, total_ms=12.5, usage={"prompt_tokens": 3, "completion_tokens": 4}, attempts=1, model="m",
                        response={"content": "x", "tool_calls": None, "finish_reason": "stop", "model": "m"})
        bad = CallResult(status=0, total_ms=None, attempts=3, error="timeout after 120s", model="m")
        for c, r in ((self.cfg.candidate("fw-llama"), ok), (self.cfg.candidate("bt-qwen"), bad)):
            rec = candidate_record(prod, c, r)
            self.assertValid(rec)
            self.assertEqual(rec["role"], "candidate")
            self.assertEqual(rec["correlation_id"], "corr-1")
            self.assertEqual(rec["case_id"], "case-001")
            self.assertEqual(rec["model_id"], c.id)
            self.assertEqual(rec["request_id"], candidate_request_id("corr-1", c.id))

    def test_deterministic_request_ids(self):
        self.assertEqual(candidate_request_id("a", "b"), candidate_request_id("a", "b"))
        self.assertNotEqual(candidate_request_id("a", "b"), candidate_request_id("a", "c"))

    def test_skips_non_production_and_unusable(self):
        d = Dispatcher(mock=True)
        self.assertEqual(asyncio.run(process_event(production_event(role="candidate"), self.cfg, d)), []
                         )
        self.assertEqual(asyncio.run(process_event(b"not json", self.cfg, d)), [])
        out = asyncio.run(process_event(production_event(request='{"messages": [', request_truncated=True), self.cfg, d))
        self.assertEqual([r["role"] for r in out], ["production"])

    def test_process_event_mock_fan_out(self):
        d = Dispatcher(mock=True)
        out = asyncio.run(process_event(json.dumps(production_event()).encode(), self.cfg, d))
        self.assertEqual([r["model_id"] for r in out], ["production", "foundry-mini", "fw-deepseek", "bt-glm", "ft-mini", "fw-llama", "bt-qwen", "vllm-onprem"])
        for r in out:
            self.assertValid(r)
        self.assertTrue(all(r["status"] == 200 for r in out))
        # model sent to Foundry types = deployment name, to external = model
        self.assertEqual(out[1]["model"], "gpt-4.1-mini")
        self.assertEqual(out[2]["model"], "fw-deepseek-v3")
        self.assertEqual(out[5]["model"], "accounts/fireworks/models/llama-v3p3-70b-instruct")
        self.assertEqual([r["provider_type"] for r in out[1:6]], ["foundry", "fireworks-foundry", "baseten-foundry", "custom-foundry", "external"])

    def test_store_helpers(self):
        recs = [production_record(production_event())]
        self.assertEqual(blob_path("corr-1", recs), "captures/2026/12/11/corr-1.jsonl")
        big = dict(recs[0], response={"content": "y" * 70000})
        ent = table_entity("corr/1", big)
        self.assertEqual(ent["PartitionKey"], "corr_1")
        self.assertEqual(ent["RowKey"], "production")
        self.assertEqual(ent["record_chunks"], 3)
        self.assertTrue(all(len(ent[k]) <= 32000 for k in ("record", "record_1", "record_2")))
        self.assertEqual(table_record(ent), big)


class ReplayEndToEndTests(unittest.TestCase):
    def setUp(self):
        os.environ.pop("UMBRA_CONFIG_B64", None)
        os.makedirs(WORK, exist_ok=True)

    def tearDown(self):
        shutil.rmtree(WORK, ignore_errors=True)

    def test_cli_mock_replay(self):
        inp, out = os.path.join(WORK, "captured.jsonl"), os.path.join(WORK, "results.jsonl")
        with open(inp, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(production_event("c-1")) + "\n")
            fh.write(json.dumps(production_event("c-2", case_id="case-002")) + "\n")
            fh.write(json.dumps(production_event("c-x", role="candidate")) + "\n")  # ignored
            fh.write("\n")
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = cli_main(["replay", "--input", inp, "--config", EXAMPLE_CONFIG, "--out", out, "--candidates", "fw-llama,vllm-onprem", "--mock"])
        self.assertEqual(rc, 0)
        self.assertIn("2 production record(s)", buf.getvalue())
        with open(out, encoding="utf-8") as fh:
            rows = [json.loads(line) for line in fh]
        self.assertEqual(len(rows), 6)
        schema = load_schema()
        for r in rows:
            self.assertEqual(schema_errors(r, schema), [])
        by_corr = {}
        for r in rows:
            by_corr.setdefault(r["correlation_id"], []).append(r["model_id"])
        self.assertEqual({k: sorted(v) for k, v in by_corr.items()},
                         {"c-1": ["fw-llama", "production", "vllm-onprem"], "c-2": ["fw-llama", "production", "vllm-onprem"]})

        # replaying again overwrites (idempotent output, same request ids)
        with redirect_stdout(io.StringIO()):
            cli_main(["replay", "--input", inp, "--config", EXAMPLE_CONFIG, "--out", out, "--candidates", "fw-llama,vllm-onprem", "--mock"])
        with open(out, encoding="utf-8") as fh:
            rows2 = [json.loads(line) for line in fh]
        self.assertEqual(sorted(r["request_id"] for r in rows), sorted(r["request_id"] for r in rows2))

    def test_local_store_appends(self):
        path = os.path.join(WORK, "s.jsonl")
        LocalStore(path).write("c", [{"a": 1}, {"b": 2}])
        with open(path, encoding="utf-8") as fh:
            self.assertEqual(len(fh.readlines()), 2)


if __name__ == "__main__":
    unittest.main()
