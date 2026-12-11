"""Input formats (umbra-capture/v1, umbra-request/v1, llm-trace/v1) and organic traffic without a dataset."""
import json
import shutil
import unittest

import _paths
from umbra_evaluator.config import load_config
from umbra_evaluator.engine import Evaluator, RunOptions
from umbra_evaluator.loader import group_captures, normalize_record


def trace(kind, corr, alias=None, content="Hello there, your plan costs EUR 10.", status=200, ms=500.0, tools=None):
    r = {"schema": "llm-trace/v1", "kind": kind, "correlationId": corr, "requestId": corr + "-r", "statusCode": status,
         "backendLatencyMs": ms, "timestamp": "2026-12-01T10:00:00Z", "content": content, "finishReason": "stop",
         "usage": {"prompt_tokens": 100, "completion_tokens": 20, "prompt_tokens_details": {"cached_tokens": 40}}}
    if alias:
        r["alias"] = alias
    if kind == "primary":
        r["request"] = json.dumps({"messages": [{"role": "user", "content": "How much is my plan? " + corr[-1]}]})
    if tools:
        r["toolCalls"] = tools
    return r


class LoaderTests(unittest.TestCase):
    def test_llm_trace_mapping(self):
        c = normalize_record(trace("shadow", "c1", alias="fw-llama", tools=[{"function": {"name": "f", "arguments": "{\"a\":1}"}}]))
        self.assertEqual((c.role, c.model_id, c.status, c.total_ms, c.cached_tokens), ("candidate", "fw-llama", 200, 500.0, 40))
        self.assertEqual(c.tool_calls, [{"name": "f", "arguments": {"a": 1}}])
        p = normalize_record(trace("primary", "c1"))
        self.assertEqual((p.role, p.model_id), ("production", "production"))
        self.assertIsInstance(p.request, dict)
        self.assertIsNone(normalize_record({"schema": "llm-trace/v1", "kind": "judge", "correlationId": "x"}))

    def test_umbra_request_and_duplicates(self):
        base = {"schema": "umbra-request/v1", "role": "candidate", "correlation_id": "c9", "model_id": "m", "status": 200,
                "response": {"content": "ok"}}
        groups, ignored = group_captures([base, dict(base, status=500), {"foo": 1}])
        self.assertEqual(ignored, 1)
        self.assertEqual(groups["c9"].candidates["m"].status, 200)  # a later failure never replaces a success


class OrganicTrafficTests(unittest.TestCase):
    def test_organic_run(self):
        out = _paths.SCRATCH / "organic"
        shutil.rmtree(out, ignore_errors=True)
        out.mkdir(parents=True)
        recs = []
        for i in range(4):
            corr = f"corr-{i}"
            recs.append(trace("primary", corr, ms=900.0))
            recs.append(trace("shadow", corr, alias="foundry-mini", ms=400.0,
                              content="Your plan costs EUR 10." if i % 2 else "Your plan costs EUR 99.", status=200 if i else 429))
        inp = out / "traces.jsonl"
        inp.write_text("\n".join(json.dumps(r) for r in recs) + "\n", encoding="utf-8")
        cfg = load_config(_paths.CONFIG)
        doc = Evaluator(cfg, RunOptions(input=str(inp), out=out, run_id="organic", mock_judge=True, log=lambda s: None)).run()
        self.assertEqual(doc["dataset"]["name"], "organic")
        self.assertEqual({c["category"] for c in doc["cases"]}, {"organic"})
        self.assertEqual(doc["monthly_requests"]["method"], "fallback")
        mini = next(m for m in doc["models"] if m["id"] == "foundry-mini")
        self.assertEqual(mini["calls"], 4)
        self.assertEqual(mini["error_rate"], 0.25)
        self.assertEqual(mini["losses"] >= 1, True)  # the failed call counts as a loss
        prod = doc["models"][0]
        self.assertEqual(prod["pass_rate"], 1)
        self.assertTrue(any("no captures" in w for w in doc["warnings"]))


if __name__ == "__main__":
    unittest.main()
