import contextlib
import io
import json
import os
import shutil
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE.parent / "src"))

from umbra_emulator import yamlmini  # noqa: E402
from umbra_emulator.cli import main  # noqa: E402
from umbra_emulator.common import compact, load_config, load_dataset, sim_models  # noqa: E402
from umbra_emulator.convert import from_csv, from_jsonl  # noqa: E402
from umbra_emulator.dryrun import degraded_answer, simulate, unit, uuid_from, variants  # noqa: E402
from umbra_emulator.runner import target_url  # noqa: E402
from umbra_emulator.status import Status  # noqa: E402

CONFIG = ROOT / "config" / "umbra.config.yaml"
DATASET = ROOT / "datasets" / "contoso-customer-support" / "cases.jsonl"
SCRATCH = ROOT / "results" / "_test" / "emulator"


def quiet(argv):
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        return main(argv)


class DryRunTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cfg = load_config(CONFIG)
        cls.cases = load_dataset(DATASET)
        cls.models = sim_models(cls.cfg)

    def test_models_from_config(self):
        self.assertEqual([m.model_id for m in self.models], ["production", "foundry-mini", "fw-llama", "bt-qwen", "vllm-onprem"])
        self.assertEqual(self.models[0].profile["quality"], 0.93)
        self.assertEqual(self.models[-1].profile["error_rate"], 0.01)

    def test_unit_and_uuid(self):
        self.assertEqual(unit(42, "production", "rag-001", 0, "quality"), unit(42, "production", "rag-001", 0, "quality"))
        self.assertTrue(0 <= unit(1, "m", "c", 0, "x") < 1)
        u = uuid_from("x")
        self.assertRegex(u, r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

    def test_deterministic_and_complete(self):
        a = simulate(self.cfg, self.models, self.cases, seed=42, repeat=2)
        b = simulate(self.cfg, self.models, self.cases, seed=42, repeat=2)
        c = simulate(self.cfg, self.models, self.cases, seed=43, repeat=2)
        self.assertEqual([compact(r) for r in a], [compact(r) for r in b])
        self.assertNotEqual([compact(r) for r in a], [compact(r) for r in c])
        self.assertEqual(len(a), len(self.cases) * 2 * 5)
        ts = sorted(r["timestamp"] for r in a)
        self.assertTrue(ts[0].startswith("2026-12-01T00:"))
        self.assertTrue(ts[-1] < "2026-12-02T00:00:00.000Z")
        prod = [r for r in a if r["role"] == "production"]
        self.assertTrue(all("request" in r for r in prod))
        self.assertTrue(all("request" not in r for r in a if r["role"] == "candidate"))
        corr = {r["correlation_id"] for r in prod}
        self.assertEqual(len(corr), len(self.cases) * 2)

    def test_quality_ordering(self):
        recs = simulate(self.cfg, self.models, self.cases, seed=42, repeat=3)
        exp = {c["id"]: c for c in self.cases}

        def good_share(mid):
            rs = [r for r in recs if r["model_id"] == mid and r["status"] == 200]
            from umbra_emulator.dryrun import good_answer
            g = 0
            for r in rs:
                ga = good_answer(exp[r["case_id"]])
                if r["response"]["content"] and ga["content"] and ga["content"] in r["response"]["content"]:
                    g += 1
                elif r["response"]["tool_calls"] and ga["tool_calls"] and \
                        r["response"]["tool_calls"][0]["function"]["arguments"] == compact(ga["tool_calls"][0][1]):
                    g += 1
            return g / len(rs)
        self.assertGreater(good_share("production"), good_share("vllm-onprem"))

    def test_variants_degrade(self):
        by_id = {c["id"]: c for c in self.cases}
        self.assertNotIn('"urgency"', degraded_answer(by_id["ext-001"], "drop_field")["content"])
        self.assertIn("```json", degraded_answer(by_id["ext-001"], "prose_wrap")["content"])
        self.assertEqual(degraded_answer(by_id["calc-003"], "alter_number")["content"].count("810.10"), 1)
        self.assertEqual(degraded_answer(by_id["cls-001"], "wrong_label")["content"], "technical_support")
        self.assertEqual(degraded_answer(by_id["tool-002"], "wrong_argument")["tool_calls"][0][1]["postcode"], "080190")
        self.assertEqual(degraded_answer(by_id["rag-001"], "truncate")["finish_reason"], "length")
        self.assertIn("wrong_language", variants(by_id["ml-001"]))

    def test_cli_bytes_identical(self):
        shutil.rmtree(SCRATCH, ignore_errors=True)
        outs = []
        for n in ("a", "b"):
            p = SCRATCH / n / "captures.jsonl"
            self.assertEqual(quiet(["dry-run", "--config", str(CONFIG), "--dataset", str(DATASET), "--out", str(p),
                                    "--seed", "42", "--repeat", "1", "--limit", "10"]), 0)
            outs.append(p.read_bytes())
        self.assertEqual(outs[0], outs[1])
        first = json.loads(outs[0].decode("utf-8").splitlines()[0])
        self.assertEqual(first["schema"], "umbra-capture/v1")


class YamlTests(unittest.TestCase):
    def test_subset_parser_matches_pyyaml(self):
        text = CONFIG.read_text(encoding="utf-8")
        mini = yamlmini.loads(text)
        self.assertEqual(mini["candidates"][3]["auth"]["prefix"], "Bearer ")
        self.assertEqual(mini["production"]["pricing"]["input_per_1m"], 2.5)
        self.assertEqual(mini["apim"]["shadow"]["include_operations"], ["chat/completions"])
        try:
            import yaml  # type: ignore
        except ImportError:
            return
        ref = yaml.safe_load(text)
        ref["production"]["api_version"] = str(ref["production"]["api_version"])
        self.assertEqual(mini["candidates"], ref["candidates"])
        self.assertEqual(mini["production"], ref["production"])
        self.assertEqual(mini["judge"], ref["judge"])

    def test_example_config(self):
        mini = yamlmini.loads((ROOT / "config" / "umbra.config.example.yaml").read_text(encoding="utf-8"))
        self.assertEqual(len(mini["candidates"]), 7)
        self.assertEqual(mini["evaluation"]["monthly_requests"], "auto")


class ConvertTests(unittest.TestCase):
    def test_csv(self):
        cases = from_csv("prompt,expected,category\nHello?,Hi!,greeting\n\"Multi, comma\",,\n")
        self.assertEqual(len(cases), 2)
        self.assertEqual(cases[0]["expected"], {"type": "text", "answer": "Hi!"})
        self.assertNotIn("expected", cases[1])
        self.assertEqual(cases[1]["messages"][-1]["content"], "Multi, comma")
        self.assertEqual(from_csv("just a prompt\n")[0]["id"], "case-0001")

    def test_chat_log(self):
        line = json.dumps({"messages": [{"role": "user", "content": "q"}, {"role": "assistant", "content": "a"}]})
        c = from_jsonl(line + "\n")[0]
        self.assertEqual(c["messages"], [{"role": "user", "content": "q"}])
        self.assertEqual(c["expected"]["answer"], "a")


class LiveRunTests(unittest.TestCase):
    def test_target_url(self):
        cfg = load_config(CONFIG)
        self.assertEqual(target_url(cfg, "https://apim.example.net/umbra/openai/", False, None),
                         "https://apim.example.net/umbra/openai/deployments/gpt-4o-prod/chat/completions?api-version=2024-10-21")
        self.assertTrue(target_url(cfg, None, True, "2025-01-01").startswith("https://my-foundry.openai.azure.com/openai/deployments/gpt-4o-prod/"))

    def test_run_against_stub(self):
        seen = []

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                seen.append((dict(self.headers), body, self.path))
                out = json.dumps({"choices": [{"message": {"content": "hi"}}], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(out)

        srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            os.environ["UMBRA_TEST_KEY"] = "secret"
            out = SCRATCH / "live"
            rc = quiet(["run", "--config", str(CONFIG), "--dataset", str(DATASET), "--endpoint",
                        f"http://127.0.0.1:{srv.server_port}/umbra/openai", "--api-key-env", "UMBRA_TEST_KEY",
                        "--limit", "3", "--repeat", "2", "--concurrency", "2", "--token-limit-param", "max_completion_tokens",
                        "--out", str(out)])
        finally:
            srv.shutdown()
        self.assertEqual(rc, 0)
        self.assertEqual(len(seen), 6)
        h, body, path = seen[0]
        lower = {k.lower(): v for k, v in h.items()}
        self.assertEqual(lower["api-key"], "secret")
        self.assertEqual(lower["x-client-app"], "umbra-emulator")
        self.assertIn("x-umbra-case-id", lower)
        self.assertIn("x-umbra-correlation-id", lower)
        self.assertIn("max_completion_tokens", body)
        self.assertTrue(path.startswith("/umbra/openai/deployments/gpt-4o-prod/chat/completions"))
        logs = list(out.glob("*.jsonl"))
        self.assertEqual(len(logs), 1)
        self.assertEqual(len(logs[0].read_text().splitlines()), 6)

    def test_status_snapshot(self):
        s = Status()
        s.start("x", 2, ["production"])
        s.record("production", True, 100.0)
        s.record("production", False, 300.0)
        snap = s.snapshot()
        self.assertEqual(snap["models"]["production"]["errors"], 1)
        self.assertEqual(snap["models"]["production"]["p50"], 200.0)


if __name__ == "__main__":
    unittest.main()
