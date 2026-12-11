import json
import unittest

from tests.helpers import PKG_ROOT  # noqa: F401  (sets sys.path)
from umbra_dispatcher.config import build_config
from umbra_dispatcher.normalize import DROP_PARAMS, build_candidate_body, neutralize, parse_request


def _candidate(**extra):
    raw = {"candidates": [{"id": "c1", "type": "fireworks", "model": "m-1", "base_url": "https://x/v1", **extra}]}
    return build_config(raw).candidates[0]


class NormalizeTests(unittest.TestCase):
    def test_neutralize_drops_and_renames(self):
        body = {
            "model": "gpt-4o",
            "messages": [{"role": "developer", "content": "sys"}, {"role": "user", "content": "hi"}],
            "max_completion_tokens": 500,
            **{p: "x" for p in DROP_PARAMS},
        }
        out = neutralize(body)
        for p in DROP_PARAMS:
            self.assertNotIn(p, out)
        self.assertEqual(out["max_tokens"], 500)
        self.assertNotIn("max_completion_tokens", out)
        self.assertEqual(out["messages"][0]["role"], "system")
        self.assertEqual(body["messages"][0]["role"], "developer", "input must not be mutated")

    def test_existing_max_tokens_wins(self):
        out = neutralize({"messages": [], "max_tokens": 10, "max_completion_tokens": 99})
        self.assertEqual(out["max_tokens"], 10)
        self.assertNotIn("max_completion_tokens", out)

    def test_candidate_pipeline(self):
        c = _candidate(drop_params=["logprobs", "top_p"], request_overrides={"temperature": 0.2, "extra": {"a": 1}}, min_max_tokens=2048)
        body = {"model": "gpt-4o", "messages": [{"role": "user", "content": "q"}], "logprobs": True, "top_p": 0.9, "max_tokens": 100, "stream": True}
        out = build_candidate_body(body, c)
        self.assertEqual(out["model"], "m-1")
        self.assertNotIn("logprobs", out)
        self.assertNotIn("top_p", out)
        self.assertNotIn("stream", out)
        self.assertEqual(out["temperature"], 0.2)
        self.assertEqual(out["extra"], {"a": 1})
        self.assertEqual(out["max_tokens"], 2048)

    def test_floor_does_not_lower_and_sets_when_missing(self):
        c = _candidate(min_max_tokens=100)
        self.assertEqual(build_candidate_body({"messages": [], "max_tokens": 500}, c)["max_tokens"], 500)
        self.assertEqual(build_candidate_body({"messages": []}, c)["max_tokens"], 100)
        self.assertNotIn("max_tokens", build_candidate_body({"messages": []}, _candidate()))

    def test_override_model_is_replaced_by_candidate_model(self):
        c = _candidate(request_overrides={"model": "other"})
        self.assertEqual(build_candidate_body({"messages": []}, c)["model"], "m-1")

    def test_parse_request(self):
        self.assertIsNone(parse_request(None))
        self.assertIsNone(parse_request(""))
        self.assertIsNone(parse_request('{"messages": [1'))  # truncated
        self.assertIsNone(parse_request({"prompt": "x"}))
        self.assertEqual(parse_request(json.dumps({"messages": []})), {"messages": []})


if __name__ == "__main__":
    unittest.main()
