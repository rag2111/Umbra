import base64
import json
import os
import unittest
from unittest import mock

from tests.helpers import EXAMPLE_CONFIG
from umbra_dispatcher.config import ConfigError, build_config, load_config, parse_yaml
from umbra_dispatcher.providers import build_provider, foundry_chat_url


class ConfigTests(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(os.environ, {}, clear=False)
        self._env.start()
        for k in ("UMBRA_CONFIG_B64", "UMBRA_CONFIG_PATH", "UMBRA_FOUNDRY_ENDPOINTS"):
            os.environ.pop(k, None)

    def tearDown(self):
        self._env.stop()

    def test_example_config_defaults(self):
        cfg = load_config(EXAMPLE_CONFIG)
        ids = [c.id for c in cfg.candidates]
        self.assertEqual(ids, ["foundry-mini", "fw-deepseek", "bt-glm", "ft-mini", "fw-llama", "bt-qwen", "vllm-onprem"])
        for c in cfg.candidates:
            self.assertTrue(c.enabled)
            self.assertEqual(c.timeout_seconds, 120)
            self.assertEqual(c.retries, 2)
            self.assertEqual(c.max_concurrency, 8)
        fm = cfg.candidate("foundry-mini")
        self.assertEqual(fm.model, "gpt-4.1-mini")
        self.assertEqual(fm.auth, "managed_identity")
        self.assertEqual(fm.foundry_account_name, "my-foundry")  # production default
        self.assertEqual(cfg.candidate("fw-deepseek").foundry_account_name, "my-foundry-cand")
        self.assertEqual(cfg.candidate("ft-mini").model, "gpt-4.1-mini-ft-support")
        vl = cfg.candidate("vllm-onprem")
        self.assertEqual(vl.auth, {"header": "Authorization", "secret": "selfhosted-key", "prefix": "Bearer "})
        self.assertFalse(cfg.stream)
        self.assertEqual(cfg.results_store, "blob")

    def test_builtin_yaml_parser_matches_pyyaml_subset(self):
        with open(EXAMPLE_CONFIG, encoding="utf-8") as fh:
            text = fh.read()
        real_import = __import__

        def no_yaml(name, *a, **k):
            if name == "yaml":
                raise ImportError("simulated")
            return real_import(name, *a, **k)

        with mock.patch("builtins.__import__", side_effect=no_yaml):
            parsed = parse_yaml(text)
        self.assertEqual(parsed["candidates"][1]["pricing"], {"input_per_1m": 0.9, "output_per_1m": 0.9})
        self.assertEqual(parsed["apim"]["shadow"]["include_operations"], ["chat/completions"])
        self.assertEqual(parsed["candidates"][6]["auth"]["prefix"], "Bearer ")
        self.assertEqual(parsed["dispatcher"]["default_retries"], 2)
        self.assertEqual(parsed["production"]["api_version"], "2024-10-21")
        try:
            import yaml  # type: ignore
        except ImportError:
            return
        expected = yaml.safe_load(text)  # PyYAML turns 2024-10-21 into a date, so compare the dispatcher-relevant parts
        for key in ("candidates", "dispatcher", "capture", "apim"):
            self.assertEqual(parsed[key], expected[key])

    def test_overrides_and_b64(self):
        raw = {
            "dispatcher": {"default_timeout_seconds": 30, "default_retries": 0, "default_max_concurrency": 2, "stream": True},
            "candidates": [
                {"id": "a", "type": "external", "model": "x", "base_url": "https://b/v1/", "timeout_seconds": 5, "retries": 4, "max_concurrency": 1},
                {"id": "b", "type": "external", "model": "y", "base_url": "http://h/v1", "enabled": False, "auth": "none"},
            ],
            "capture": {"results_store": "table"},
        }
        with mock.patch.dict(os.environ, {"UMBRA_CONFIG_B64": base64.b64encode(json.dumps(raw).encode()).decode()}):
            cfg = load_config("does-not-exist.yaml")
        a, b = cfg.candidates
        self.assertEqual((a.timeout_seconds, a.retries, a.max_concurrency, a.base_url), (5, 4, 1, "https://b/v1"))
        self.assertEqual((b.timeout_seconds, b.retries, b.max_concurrency, b.auth), (30, 0, 2, "none"))
        self.assertTrue(cfg.stream)
        self.assertEqual([c.id for c in cfg.enabled_candidates()], ["a"])
        self.assertEqual([c.id for c in cfg.enabled_candidates(["b"])], ["b"])
        self.assertEqual(cfg.results_store, "table")
        with self.assertRaises(ConfigError):
            cfg.enabled_candidates(["nope"])

    def test_validation(self):
        with self.assertRaises(ConfigError):
            build_config({"candidates": [{"id": "x", "type": "external", "model": "m"}]})  # no base_url
        for legacy in ("nope", "fireworks", "baseten", "selfhosted"):
            with self.assertRaises(ConfigError):
                build_config({"candidates": [{"id": "x", "type": legacy, "model": "m", "base_url": "https://x/v1"}]})
        with self.assertRaises(ConfigError):
            build_config({"candidates": [{"id": "x", "type": "mock"}, {"id": "x", "type": "mock"}]})

    def test_provider_urls(self):
        cfg = load_config(EXAMPLE_CONFIG)
        self.assertEqual(build_provider(cfg.candidate("foundry-mini")).url, "https://my-foundry.openai.azure.com/openai/v1/chat/completions")
        self.assertEqual(build_provider(cfg.candidate("fw-llama")).url, "https://api.fireworks.ai/inference/v1/chat/completions")
        self.assertEqual(build_provider(cfg.candidate("bt-qwen")).url, "https://inference.baseten.co/v1/chat/completions")
        with mock.patch.dict(os.environ, {"UMBRA_FOUNDRY_ENDPOINTS": json.dumps({"my-foundry": "https://my-foundry.services.ai.azure.com/"})}):
            self.assertEqual(
                build_provider(cfg.candidate("foundry-mini")).url,
                "https://my-foundry.services.ai.azure.com/openai/v1/chat/completions",
            )
        self.assertEqual(foundry_chat_url("https://a/openai/v1"), "https://a/openai/v1/chat/completions")
        cands = build_config(
            {"production": {"foundry_account_name": "acc"},
             "candidates": [{"id": "f", "type": "fireworks-foundry", "deployment_name": "dep", "model_name": "FW-X"},
                            {"id": "b", "type": "baseten-foundry", "foundry_account_name": "other", "deployment_name": "bdep", "model_name": "B10-X"},
                            {"id": "ft", "type": "custom-foundry", "deployment_name": "ft-dep"},
                            {"id": "mc", "type": "custom-foundry", "base_url": "https://mc.inference.ml.azure.com/v1", "model": "m"}]}
        ).candidates
        f, b, ft, mc = cands
        self.assertTrue(f.uses_foundry and b.uses_foundry and ft.uses_foundry)
        self.assertFalse(mc.uses_foundry)
        self.assertEqual((f.model, ft.model), ("dep", "ft-dep"))
        self.assertEqual(build_provider(f).url, "https://acc.openai.azure.com/openai/v1/chat/completions")
        self.assertEqual(build_provider(b).url, "https://other.openai.azure.com/openai/v1/chat/completions")
        self.assertEqual(build_provider(ft).url, "https://acc.openai.azure.com/openai/v1/chat/completions")
        self.assertEqual(build_provider(mc).url, "https://mc.inference.ml.azure.com/v1/chat/completions")

    def test_provider_secret_headers(self):
        import asyncio

        cfg = load_config(EXAMPLE_CONFIG)
        env = {"UMBRA_SECRET_FIREWORKS_API_KEY": "fk", "UMBRA_SECRET_BASETEN_API_KEY": "bk", "UMBRA_SECRET_SELFHOSTED_KEY": "sk"}
        with mock.patch.dict(os.environ, env):
            h = asyncio.run(build_provider(cfg.candidate("fw-llama")).headers())
            self.assertEqual(h["Authorization"], "Bearer fk")
            h = asyncio.run(build_provider(cfg.candidate("bt-qwen")).headers())
            self.assertEqual(h["Authorization"], "Bearer bk")
            h = asyncio.run(build_provider(cfg.candidate("vllm-onprem")).headers())
            self.assertEqual(h["Authorization"], "Bearer sk")
            key_foundry = build_config(
                {"candidates": [{"id": "k", "type": "foundry", "foundry_account_name": "a", "deployment_name": "d", "auth": "key", "api_key_secret": "fw-api-key"}]}
            ).candidates[0]
            with mock.patch.dict(os.environ, {"UMBRA_SECRET_FW_API_KEY": "kk"}):
                h = asyncio.run(build_provider(key_foundry).headers())
            self.assertEqual(h["api-key"], "kk")
            self.assertNotIn("Authorization", h)
            default_secret = build_config(
                {"candidates": [{"id": "ext", "type": "external", "model": "m", "base_url": "https://x/v1"}]}
            ).candidates[0]
            with mock.patch.dict(os.environ, {"UMBRA_SECRET_EXT_API_KEY": "ek"}):
                h = asyncio.run(build_provider(default_secret).headers())
            self.assertEqual(h["Authorization"], "Bearer ek")


if __name__ == "__main__":
    unittest.main()
