import asyncio
import json
import os
import random
import unittest
from unittest import mock

from tests.helpers import HAS_HTTPX
from umbra_dispatcher.config import build_config
from umbra_dispatcher.dispatch import (
    BACKOFF_MAX_SECONDS,
    Dispatcher,
    StreamAssembler,
    backoff_delay,
    call_candidate,
    is_retryable,
    parse_retry_after,
)
from umbra_dispatcher.providers import Provider

if HAS_HTTPX:
    import httpx


def _cand(**extra):
    raw = {"candidates": [{"id": "c1", "type": "external", "model": "m", "base_url": "https://llm.test/v1", "auth": "none", **extra}]}
    return build_config(raw).candidates[0]


OK_BODY = {
    "model": "m",
    "choices": [{"index": 0, "message": {"role": "assistant", "content": "<think>hmm</think>answer"}, "finish_reason": "stop"}],
    "usage": {"prompt_tokens": 7, "completion_tokens": 3, "total_tokens": 10},
}


class RetryMathTests(unittest.TestCase):
    def test_retryable(self):
        for s in (0, 408, 429, 500, 502, 503, 599):
            self.assertTrue(is_retryable(s), s)
        for s in (200, 400, 401, 403, 404, 422):
            self.assertFalse(is_retryable(s), s)

    def test_parse_retry_after(self):
        self.assertEqual(parse_retry_after({"retry-after": "3"}), 3.0)
        self.assertEqual(parse_retry_after({"retry-after-ms": "1500"}), 1.5)
        self.assertEqual(parse_retry_after({"x-ms-retry-after-ms": "250"}), 0.25)
        self.assertIsNone(parse_retry_after({}))
        self.assertIsNone(parse_retry_after({"retry-after": "garbage"}))
        self.assertEqual(parse_retry_after({"retry-after": "Wed, 21 Oct 2015 07:28:00 GMT"}), 0.0)  # past date

    def test_backoff(self):
        rng = random.Random(1)
        self.assertEqual(backoff_delay(1, 4.0), 4.0)
        d1, d2, d3 = (backoff_delay(a, None, rng) for a in (1, 2, 3))
        self.assertTrue(1.0 <= d1 <= 1.5 and 2.0 <= d2 <= 3.0 and 4.0 <= d3 <= 6.0, (d1, d2, d3))
        self.assertLessEqual(backoff_delay(30, None, rng), BACKOFF_MAX_SECONDS * 1.5)

    def test_stream_assembler(self):
        asm = StreamAssembler()
        asm.feed({"model": "m", "choices": [{"delta": {"role": "assistant"}}]}, 1.0)
        asm.feed({"choices": [{"delta": {"content": "Hel"}}]}, 2.0)
        asm.feed({"choices": [{"delta": {"content": "lo"}}]}, 3.0)
        asm.feed({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "t1", "type": "function", "function": {"name": "get", "arguments": '{"a"'}}]}}]}, 4.0)
        asm.feed({"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": ":1}"}}]}, "finish_reason": "tool_calls"}]}, 5.0)
        asm.feed({"choices": [], "usage": {"prompt_tokens": 1, "completion_tokens": 2}}, 6.0)
        r = asm.response()
        self.assertEqual(r["content"], "Hello")
        self.assertEqual(r["tool_calls"], [{"id": "t1", "type": "function", "function": {"name": "get", "arguments": '{"a":1}'}}])
        self.assertEqual(r["finish_reason"], "tool_calls")
        self.assertEqual(asm.usage, {"prompt_tokens": 1, "completion_tokens": 2})
        self.assertEqual(asm.ttft_at, 2.0)

    def test_mock_provider_without_network(self):
        c = _cand()
        res = asyncio.run(call_candidate(None, Provider("c1", "mock", "mock://", mock=True), c, {"model": "m", "messages": [{"role": "user", "content": "hi"}]}))
        self.assertEqual(res.status, 200)
        self.assertEqual(res.attempts, 1)
        self.assertIn("hi", res.response["content"])
        res2 = asyncio.run(call_candidate(None, Provider("c1", "mock", "mock://", mock=True), c, {"model": "m", "messages": [{"role": "user", "content": "hi"}]}))
        self.assertEqual(res.total_ms, res2.total_ms, "mock must be deterministic")


@unittest.skipUnless(HAS_HTTPX, "httpx not installed")
class HttpDispatchTests(unittest.TestCase):
    def setUp(self):
        self.sleeps = []

    async def _sleep(self, s):
        self.sleeps.append(s)

    def _run(self, handler, candidate, stream=False, body=None):
        async def go():
            async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
                provider = Provider(candidate.id, candidate.type, candidate.base_url + "/chat/completions")
                return await call_candidate(client, provider, candidate, body or {"model": "m", "messages": [{"role": "user", "content": "q"}]}, stream, self._sleep)

        return asyncio.run(go())

    def test_429_then_200_honours_retry_after(self):
        calls = []

        def handler(request):
            calls.append(json.loads(request.content))
            if len(calls) == 1:
                return httpx.Response(429, headers={"Retry-After": "7"}, text="rate limited")
            return httpx.Response(200, json=OK_BODY)

        res = self._run(handler, _cand(retries=2))
        self.assertEqual(res.status, 200)
        self.assertEqual(res.attempts, 2)
        self.assertEqual(self.sleeps, [7.0])
        self.assertIsNone(res.error)
        self.assertEqual(res.response["content"], "<think>hmm</think>answer", "content must not be stripped")
        self.assertEqual(res.usage["prompt_tokens"], 7)
        self.assertIsNotNone(res.total_ms)

    def test_500_exhausts_retries_with_backoff(self):
        res = self._run(lambda r: httpx.Response(503, text="x" * 5000), _cand(retries=2))
        self.assertEqual(res.status, 503)
        self.assertEqual(res.attempts, 3)
        self.assertEqual(len(self.sleeps), 2)
        self.assertTrue(1.0 <= self.sleeps[0] <= 1.5 and 2.0 <= self.sleeps[1] <= 3.0, self.sleeps)
        self.assertEqual(len(res.error), 4000)

    def test_400_is_not_retried(self):
        res = self._run(lambda r: httpx.Response(400, text="bad"), _cand(retries=3))
        self.assertEqual((res.status, res.attempts, res.error), (400, 1, "bad"))
        self.assertEqual(self.sleeps, [])

    def test_timeout_gives_status_0(self):
        async def handler(request):
            await asyncio.sleep(5)
            return httpx.Response(200, json=OK_BODY)

        res = self._run(handler, _cand(retries=1, timeout_seconds=0.05))
        self.assertEqual(res.status, 0)
        self.assertEqual(res.attempts, 2)
        self.assertIn("timeout", res.error)
        self.assertIsNone(res.response)

    def test_transport_error_gives_status_0(self):
        def handler(request):
            raise httpx.ConnectError("boom", request=request)

        res = self._run(handler, _cand(retries=0))
        self.assertEqual((res.status, res.attempts), (0, 1))
        self.assertIn("ConnectError", res.error)

    def test_streaming_ttft_and_assembly(self):
        chunks = [
            {"model": "m", "choices": [{"index": 0, "delta": {"role": "assistant"}}]},
            {"model": "m", "choices": [{"index": 0, "delta": {"content": "Hi "}}]},
            {"model": "m", "choices": [{"index": 0, "delta": {"content": "there"}, "finish_reason": "stop"}]},
            {"model": "m", "choices": [], "usage": {"prompt_tokens": 5, "completion_tokens": 2}},
        ]
        sse = "".join(f"data: {json.dumps(c)}\n\n" for c in chunks) + "data: [DONE]\n\n"
        seen = {}

        def handler(request):
            seen.update(json.loads(request.content))
            return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse.encode())

        res = self._run(handler, _cand(), stream=True)
        self.assertTrue(seen["stream"])
        self.assertEqual(seen["stream_options"], {"include_usage": True})
        self.assertEqual(res.status, 200)
        self.assertTrue(res.stream)
        self.assertEqual(res.response["content"], "Hi there")
        self.assertEqual(res.response["finish_reason"], "stop")
        self.assertEqual(res.usage, {"prompt_tokens": 5, "completion_tokens": 2})
        self.assertIsNotNone(res.ttft_ms)
        self.assertLessEqual(res.ttft_ms, res.total_ms)

    def test_semaphore_limits_concurrency(self):
        state = {"now": 0, "max": 0}

        async def handler(request):
            state["now"] += 1
            state["max"] = max(state["max"], state["now"])
            await asyncio.sleep(0.02)
            state["now"] -= 1
            return httpx.Response(200, json=OK_BODY)

        cand = _cand(max_concurrency=2)

        async def go():
            async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
                d = Dispatcher(client=client)
                with mock.patch.dict(os.environ, {"UMBRA_SECRET_X": "unused"}):
                    return await asyncio.gather(*(d.call(cand, {"messages": [{"role": "user", "content": str(i)}]}) for i in range(6)))

        results = asyncio.run(go())
        self.assertTrue(all(r.status == 200 for r in results))
        self.assertEqual(state["max"], 2)


if __name__ == "__main__":
    unittest.main()
