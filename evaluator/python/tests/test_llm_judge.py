"""LLM judge path against a local OpenAI-compatible stub: prompts, pairwise swap, retries and cache."""
import json
import os
import shutil
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import _paths
from umbra_evaluator.config import load_config
from umbra_evaluator.engine import Evaluator, RunOptions

try:
    from umbra_emulator.common import load_config as emu_cfg, load_dataset, sim_models
    from umbra_emulator.dryrun import record_line, simulate
except ImportError:  # pragma: no cover
    simulate = None


class Stub(BaseHTTPRequestHandler):
    calls = []
    fail_first = True

    def log_message(self, *a):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        Stub.calls.append((self.path, dict(self.headers), body))
        if Stub.fail_first:
            Stub.fail_first = False
            self.send_response(429)
            self.send_header("Retry-After", "0")
            self.end_headers()
            return
        prompt = body["messages"][-1]["content"]
        if "## ANSWER A" in prompt:
            # always prefer A -> position bias -> tie after the swap
            content = json.dumps({"winner": "A", "reason": "A is better"})
        else:
            crit = [line.split(" (weight")[0][2:] for line in prompt.splitlines() if line.startswith("- ") and "(weight" in line]
            content = json.dumps({"scores": {c: 8 for c in crit}, "rationale": {c: "fine" for c in crit}, "summary": "ok"})
        out = json.dumps({"choices": [{"message": {"content": content}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(out)


@unittest.skipIf(simulate is None, "emulator sources not found")
class LLMJudgeTests(unittest.TestCase):
    def test_openai_judge_with_cache(self):
        out = _paths.SCRATCH / "llm"
        shutil.rmtree(out, ignore_errors=True)
        out.mkdir(parents=True)
        raw = emu_cfg(_paths.CONFIG)
        cases = load_dataset(_paths.DATASET)[:2]
        recs = simulate(raw, sim_models(raw)[:2], cases, seed=1, repeat=1)
        cap = out / "captures.jsonl"
        cap.write_text("".join(record_line(r) + "\n" for r in recs), encoding="utf-8")

        srv = ThreadingHTTPServer(("127.0.0.1", 0), Stub)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            cfg = load_config(_paths.CONFIG)
            cfg.raw["judge"] = {"type": "openai", "endpoint": f"http://127.0.0.1:{srv.server_port}/v1", "model": "judge-x",
                                "api_key_env": "UMBRA_TEST_JUDGE_KEY"}
            os.environ["UMBRA_TEST_JUDGE_KEY"] = "k"
            opts = RunOptions(input=str(cap), out=out, run_id="llm", dataset=str(_paths.DATASET),
                              rubric=str(_paths.ROOT / "config" / "rubrics" / "default.yaml"), workers=2, log=lambda s: None,
                              entry_points=False)
            doc = Evaluator(cfg, opts).run()
            n_first = len(Stub.calls)
            # 2 calls x (prod + cand) pointwise + 2 pairwise x 2 orders = 8 (+1 retried 429), minus failed calls
            self.assertGreaterEqual(n_first, 5)
            path, headers, body = Stub.calls[-1]
            self.assertEqual(path, "/v1/chat/completions")
            lower = {k.lower(): v for k, v in headers.items()}
            self.assertEqual(lower["authorization"], "Bearer k")
            self.assertEqual(lower["x-umbra-skip"], "true")
            self.assertEqual(body["model"], "judge-x")
            self.assertEqual(body["response_format"], {"type": "json_object"})
            cell = doc["cases"][0]["calls"][0]["candidates"]["foundry-mini"]
            if cell["status"] == "ok":
                self.assertEqual(cell["judge_summary"], "ok")
                self.assertEqual(cell["rationale"]["correctness"], "fine")
                self.assertEqual(cell["pairwise"], "tie")  # A/B then B/A both "A" -> position bias -> tie
            self.assertEqual(doc["config_summary"]["judge"]["model"], "judge-x")
            self.assertTrue((out / "judge-cache.jsonl").exists())
            # second run: served from cache, no new HTTP calls
            Evaluator(cfg, opts).run()
            self.assertEqual(len(Stub.calls), n_first)
        finally:
            srv.shutdown()
            os.environ.pop("UMBRA_TEST_JUDGE_KEY", None)


if __name__ == "__main__":
    unittest.main()
