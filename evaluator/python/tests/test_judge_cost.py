import unittest

import _paths
from umbra_evaluator.config import load_rubric
from umbra_evaluator.judge import (
    combine_pairwise, mock_pointwise, parse_pairwise, parse_pointwise, pointwise_prompt, sampled, weighted,
)
from umbra_evaluator.metrics import CellInput, compute
from umbra_evaluator.pricing import call_cost
from umbra_evaluator.similarity import fnv1a32, hash_similarity

RUBRIC = load_rubric(_paths.ROOT / "config" / "rubrics" / "default.yaml")


class PairwiseTests(unittest.TestCase):
    def test_mapping_with_swap(self):
        # first run: candidate is A; second run: candidate is B
        self.assertEqual(combine_pairwise("A", "B"), "win")
        self.assertEqual(combine_pairwise("B", "A"), "loss")
        self.assertEqual(combine_pairwise("A", "A"), "tie")   # position bias -> tie
        self.assertEqual(combine_pairwise("tie", "B"), "tie")
        self.assertEqual(combine_pairwise("A", None), "win")
        self.assertEqual(combine_pairwise("B", None), "loss")

    def test_parse(self):
        self.assertEqual(parse_pairwise('noise {"winner": "b", "reason": "x"}'), ("B", "x"))
        self.assertEqual(parse_pairwise('{"winner": "TIE"}'), ("tie", ""))
        self.assertIsNone(parse_pairwise("no json"))


class RubricTests(unittest.TestCase):
    def test_scenario_and_override_weights(self):
        w = RUBRIC.weights_for("classification", None)
        self.assertNotIn("tone", w)
        self.assertNotIn("groundedness", w)
        self.assertAlmostEqual(sum(w.values()), 1.0)
        self.assertAlmostEqual(w["correctness"], 0.55 / (0.55 + 0.15 + 0.15 + 0.25 + 0.10))
        w2 = RUBRIC.weights_for("rag_qa", {"weights": {"groundedness": 0.45}})
        self.assertAlmostEqual(w2["groundedness"], 0.45 / (0.30 + 0.15 + 0.45 + 0.15 + 0.10 + 0.10 + 0.05))

    def test_extends(self):
        r = load_rubric(_paths.ROOT / "config" / "rubrics" / "strict-json.yaml")
        self.assertEqual(r.name, "strict-json")
        self.assertEqual(r.criterion_ids(), ["correctness", "completeness", "format", "safety"])
        self.assertEqual(r.hard_checks["cap_score"], 1.0)
        self.assertEqual(r.thresholds["pass_score"], 8.0)
        self.assertEqual(r.thresholds["ready_to_replace"]["min_pass_rate"], 0.90)  # inherited
        self.assertTrue(r.judge["pairwise"])

    def test_weighted_and_parse(self):
        w = {"a": 0.75, "b": 0.25}
        self.assertEqual(weighted({"a": 8, "b": 4}, w, ["a", "b"]), 7.0)
        self.assertEqual(weighted({"a": 8}, w, ["a", "b"]), 8.0)
        p = parse_pointwise('```json\n{"scores": {"a": 11, "b": "x"}, "rationale": {"a": "ok"}, "summary": "s"}\n```', w)
        self.assertEqual(p["scores"], {"a": 10.0})
        self.assertEqual(p["rationale"], {"a": "ok"})

    def test_sampling_deterministic(self):
        self.assertTrue(sampled("x", 1.0))
        self.assertFalse(sampled("x", 0.0))
        picks = [sampled(f"case-{i}", 0.5) for i in range(200)]
        self.assertEqual(picks, [sampled(f"case-{i}", 0.5) for i in range(200)])
        self.assertTrue(60 < sum(picks) < 140)


class MockJudgeTests(unittest.TestCase):
    def _inp(self, answer):
        exp = {"type": "text", "answer": "Total EUR 39.99.", "must_include": ["39.99"], "numbers": [39.99]}
        return CellInput(ok=True, answer=answer, tool_calls=[], finish_reason="stop", completion_tokens=5,
                         total_ms=500.0, expected=exp, request={"messages": [{"role": "user", "content": "q"}]},
                         context=[], category="reasoning_math", role="candidate", prod_ok=True, prod_answer="Total EUR 39.99.")

    def test_deterministic_and_discriminating(self):
        w = RUBRIC.weights_for("reasoning_math", None)
        order = RUBRIC.criterion_ids()
        good = self._inp("Total EUR 39.99.")
        bad = self._inp("Total EUR 41.99.")
        mg = compute(good, RUBRIC.hard_checks)["metrics"]
        mb = compute(bad, RUBRIC.hard_checks)["metrics"]
        r1 = mock_pointwise(good, mg, mg["similarity_expected"], w, order)
        r2 = mock_pointwise(good, mg, mg["similarity_expected"], w, order)
        self.assertEqual(r1, r2)
        rb = mock_pointwise(bad, mb, mb["similarity_expected"], w, order)
        self.assertGreater(weighted(r1["scores"], w, order), RUBRIC.thresholds["pass_score"])
        self.assertLess(weighted(rb["scores"], w, order), RUBRIC.thresholds["pass_score"])
        self.assertTrue(all(isinstance(v, float) and v == int(v) for v in r1["scores"].values()))

    def test_prompt_placeholders(self):
        inp = self._inp("Total EUR 39.99.")
        p = pointwise_prompt(RUBRIC, inp, RUBRIC.weights_for("reasoning_math", None), "REF")
        self.assertIn("## EXPECTED ANSWER (ground truth)\nTotal EUR 39.99.", p)
        self.assertIn("## REFERENCE ANSWER (production)\nREF", p)
        self.assertIn("- correctness (weight", p)
        self.assertNotIn("{candidate}", p)


class CostAndSimilarityTests(unittest.TestCase):
    def test_token_cost_with_cache(self):
        p = {"input_per_1m": 2.5, "output_per_1m": 10.0, "cached_input_per_1m": 1.25}
        self.assertAlmostEqual(call_cost(p, 1000, 400, 200, 1000), (600 * 2.5 + 400 * 1.25 + 200 * 10.0) / 1e6)
        self.assertAlmostEqual(call_cost({"input_per_1m": 1, "output_per_1m": 1}, 100, 50, 0, 1), 100 / 1e6)

    def test_per_hour(self):
        self.assertAlmostEqual(call_cost({"per_hour": 3.2}, None, 0, None, 1_000_000), 3.2 * 730 / 1_000_000)

    def test_unpriced(self):
        self.assertIsNone(call_cost({"input_per_1m": 0.0, "output_per_1m": 0.0}, 10, 0, 10, 1))
        self.assertIsNone(call_cost({}, 10, 0, 10, 1))

    def test_fnv_and_cosine(self):
        self.assertEqual(fnv1a32(b""), 0x811C9DC5)
        self.assertEqual(fnv1a32(b"a"), 0xE40C292C)
        self.assertEqual(fnv1a32(b"foobar"), 0xBF9CF968)
        self.assertEqual(hash_similarity("Hello world", "hello, WORLD!"), 1.0)
        self.assertEqual(hash_similarity("", ""), 1.0)
        self.assertEqual(hash_similarity("abc", ""), 0.0)
        s = hash_similarity("the refund is 809.10 euros", "refund of 809.10 EUR")
        self.assertTrue(0.2 < s < 0.9)


if __name__ == "__main__":
    unittest.main()
