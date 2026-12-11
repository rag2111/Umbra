import os
import unittest

from umbra_evaluator import judge as J


class JudgeAuthHeaderTests(unittest.TestCase):
    """Regression: the judge must send a real bearer credential, never a placeholder."""

    def _client(self, type_, key_env=None):
        c = J.LLMJudge.__new__(J.LLMJudge)
        c.s = type("S", (), {"type": type_, "api_key_env": key_env})()

        class FakeTokens:
            def get(self):
                return "tok-123"
        c.tokens = FakeTokens()
        return c

    def test_openai_uses_bearer_key(self):
        os.environ["UMBRA_TEST_JUDGE_KEY"] = "sk-test"
        try:
            h = self._client("openai", "UMBRA_TEST_JUDGE_KEY")._headers()
        finally:
            del os.environ["UMBRA_TEST_JUDGE_KEY"]
        self.assertEqual(h["Authorization"], "Bearer sk-test")

    def test_foundry_keyless_uses_entra_token(self):
        h = self._client("foundry")._headers()
        self.assertEqual(h["Authorization"], "Bearer tok-123")
        self.assertEqual(h["x-umbra-skip"], "true")

    def test_foundry_key_uses_api_key_header(self):
        os.environ["UMBRA_TEST_JUDGE_KEY"] = "k"
        try:
            h = self._client("foundry", "UMBRA_TEST_JUDGE_KEY")._headers()
        finally:
            del os.environ["UMBRA_TEST_JUDGE_KEY"]
        self.assertEqual(h["api-key"], "k")
        self.assertNotIn("Authorization", h)


if __name__ == "__main__":
    unittest.main()
