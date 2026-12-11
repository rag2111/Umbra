"""dry-run (emulator) -> evaluate (mock judge) -> results.json validates, is deterministic, HTML renders."""
import contextlib
import io
import json
import os
import shutil
import subprocess
import unittest

import _paths
from umbra_evaluator.cli import main as eval_main
from umbra_evaluator.jsonschema_lite import validate
from umbra_evaluator.output import JSON_PLACEHOLDER, LOGO_PLACEHOLDER, embed_json, render_html

try:
    from umbra_emulator.cli import main as emu_main
except ImportError:  # pragma: no cover
    emu_main = None

FIXED = "2026-12-11T09:00:00Z"


def run_quiet(fn, argv):
    buf_out, buf_err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
        rc = fn(argv)
    return rc, buf_out.getvalue(), buf_err.getvalue()


@unittest.skipIf(emu_main is None, "emulator sources not found")
class EndToEndTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = _paths.SCRATCH / "e2e"
        shutil.rmtree(cls.dir, ignore_errors=True)
        cls.dir.mkdir(parents=True)
        cls.captures = cls.dir / "captures.jsonl"
        rc, _, _ = run_quiet(emu_main, ["dry-run", "--config", str(_paths.CONFIG), "--dataset", str(_paths.DATASET),
                                        "--out", str(cls.captures), "--seed", "7", "--repeat", "2", "--limit", "30"])
        assert rc == 0
        cls.old_env = os.environ.get("UMBRA_FIXED_NOW")
        os.environ["UMBRA_FIXED_NOW"] = FIXED
        cls.outs = []
        for name in ("a", "b"):
            out = cls.dir / name
            rc, stdout, _ = run_quiet(eval_main, [
                "run", "--config", str(_paths.CONFIG), "--input", str(cls.captures), "--out", str(out),
                "--run-id", "e2e", "--mock-judge", "--dataset", str(_paths.DATASET), "--monthly-requests", "2000000",
                "--plugin", str(_paths.PKG / "examples" / "word_count_metric.py") + ":WordCountMetric",
            ])
            assert rc == 0, stdout
            cls.outs.append(out)
        cls.console = stdout
        cls.doc = json.loads((cls.outs[0] / "results.json").read_text(encoding="utf-8"))

    @classmethod
    def tearDownClass(cls):
        if cls.old_env is None:
            os.environ.pop("UMBRA_FIXED_NOW", None)
        else:
            os.environ["UMBRA_FIXED_NOW"] = cls.old_env

    def test_schema_valid(self):
        schema = json.loads(_paths.RESULTS_SCHEMA.read_text(encoding="utf-8"))
        self.assertEqual(validate(self.doc, schema), [])
        rc, out, _ = run_quiet(eval_main, ["validate", "--results", str(self.outs[0] / "results.json")])
        self.assertEqual(rc, 0, out)

    def test_captures_valid(self):
        schema = json.loads(_paths.CAPTURE_SCHEMA.read_text(encoding="utf-8"))
        for line in self.captures.read_text(encoding="utf-8").splitlines():
            self.assertEqual(validate(json.loads(line), schema), [])

    def test_deterministic_bytes(self):
        for f in ("results.json", "results.csv", "scoreboard.html"):
            self.assertEqual((self.outs[0] / f).read_bytes(), (self.outs[1] / f).read_bytes(), f)
        self.assertEqual(self.doc["generated_at"], FIXED)

    def test_content(self):
        d = self.doc
        self.assertEqual(d["dataset"], {"name": "contoso-customer-support", "cases": 30, "calls": 60, "categories": 6})
        self.assertEqual([m["id"] for m in d["models"]], ["production", "foundry-mini", "fw-llama", "bt-qwen", "vllm-onprem"])
        self.assertEqual(d["monthly_requests"], {"value": 2000000, "method": "cli"})
        vllm = d["models"][-1]
        self.assertEqual(vllm["pricing_mode"], "fixed")
        self.assertEqual(vllm["projected_monthly_cost"], 2336)
        cell = d["cases"][0]["calls"][0]["candidates"]["foundry-mini"]
        self.assertIn("word_count", cell["metrics"]["custom"])
        self.assertEqual(d["config_summary"]["plugins"], ["word_count"])
        for m in d["models"][1:]:
            self.assertIn(m["recommendation"]["status"], ("ready_to_replace", "ready_for_subset", "not_ready"))
        self.assertIn("Model", self.console)

    def test_html(self):
        html = (self.outs[0] / "scoreboard.html").read_text(encoding="utf-8")
        self.assertNotIn(JSON_PLACEHOLDER, html)
        self.assertNotIn(LOGO_PLACEHOLDER, html)
        self.assertIn("data:image/png;base64,", html)
        text = (self.outs[0] / "results.json").read_text(encoding="utf-8")
        self.assertIn(embed_json(text), html)
        node = shutil.which("node")
        if node:
            r = subprocess.run([node, str(_paths.HERE / "js" / "scoreboard_smoke.js"), str(self.outs[0] / "scoreboard.html")],
                               capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)

    def test_rescoreboard_identical(self):
        out = self.dir / "re.html"
        rc, _, _ = run_quiet(eval_main, ["scoreboard", "--results", str(self.outs[0] / "results.json"), "--out", str(out)])
        self.assertEqual(rc, 0)
        self.assertEqual(out.read_bytes(), (self.outs[0] / "scoreboard.html").read_bytes())


class InjectionTests(unittest.TestCase):
    def test_render_contract(self):
        tpl = "<img src=\"" + LOGO_PLACEHOLDER + "\"><script type=\"application/json\">" + JSON_PLACEHOLDER + "</script>"
        html = render_html(tpl, '{"a": "</script><!--x"}\n', "data:image/png;base64,AA==")
        self.assertEqual(html, '<img src="data:image/png;base64,AA=="><script type="application/json">{"a": "<\\/script><\\u0021--x"}</script>')
        self.assertEqual(json.loads('{"a": "<\\/script><\\u0021--x"}')["a"], "</script><!--x")


if __name__ == "__main__":
    unittest.main()
