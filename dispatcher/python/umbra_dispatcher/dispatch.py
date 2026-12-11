"""Async fan-out of one production request to every enabled candidate.

Per candidate: asyncio.Semaphore(max_concurrency), overall timeout per attempt, retries with exponential
back-off + jitter that honours Retry-After on 429 / 5xx / timeouts / transport errors, optional SSE
streaming with TTFT measurement. Content is returned verbatim (the evaluators strip <think> blocks).
"""

from __future__ import annotations

import asyncio
import email.utils
import json
import random
import time
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable

from .config import Candidate
from .normalize import build_candidate_body
from .providers import Provider, build_provider, mock_completion
from .telemetry import candidate_span

try:  # httpx is only needed for real (non-mock) calls
    import httpx
except ImportError:  # pragma: no cover - exercised when httpx is absent
    httpx = None  # type: ignore

MAX_ERROR_CHARS = 4000
RETRYABLE_STATUS = {408, 409, 425, 429}
BACKOFF_BASE_SECONDS = 1.0
BACKOFF_MAX_SECONDS = 60.0
RETRY_AFTER_MAX_SECONDS = 120.0

Sleep = Callable[[float], Awaitable[None]]


@dataclass
class CallResult:
    status: int = 0
    stream: bool = False
    total_ms: float | None = None
    ttft_ms: float | None = None
    usage: dict[str, Any] | None = None
    response: dict[str, Any] | None = None
    error: str | None = None
    attempts: int = 0
    model: str = ""
    retry_after: float | None = field(default=None, repr=False)


def is_retryable(status: int) -> bool:
    return status == 0 or status in RETRYABLE_STATUS or 500 <= status <= 599


def parse_retry_after(headers: Any) -> float | None:
    """Seconds to wait from retry-after-ms / x-ms-retry-after-ms / Retry-After (seconds or HTTP date)."""
    if not headers:
        return None
    get = headers.get
    for name in ("retry-after-ms", "x-ms-retry-after-ms"):
        v = get(name)
        if v:
            try:
                return max(0.0, float(v) / 1000.0)
            except ValueError:
                pass
    v = get("retry-after")
    if not v:
        return None
    try:
        return max(0.0, float(v))
    except ValueError:
        pass
    try:
        dt = email.utils.parsedate_to_datetime(v)
        return max(0.0, dt.timestamp() - time.time())
    except (TypeError, ValueError):
        return None


def backoff_delay(attempt: int, retry_after: float | None, rng: random.Random | None = None) -> float:
    """attempt is 1-based (the attempt that just failed). Retry-After wins when present."""
    if retry_after is not None:
        return min(retry_after, RETRY_AFTER_MAX_SECONDS)
    r = rng or random
    base = min(BACKOFF_MAX_SECONDS, BACKOFF_BASE_SECONDS * (2 ** (attempt - 1)))
    return base + r.uniform(0, base / 2)


def _truncate(text: str | None) -> str | None:
    if text is None:
        return None
    return text if len(text) <= MAX_ERROR_CHARS else text[:MAX_ERROR_CHARS]


def parse_completion(data: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any] | None]:
    response: dict[str, Any] = {"content": None, "tool_calls": None, "finish_reason": None, "model": data.get("model")}
    choices = data.get("choices") or []
    if choices and isinstance(choices[0], dict):
        msg = choices[0].get("message") or {}
        response["content"] = msg.get("content")
        response["tool_calls"] = msg.get("tool_calls") or None
        response["finish_reason"] = choices[0].get("finish_reason")
    usage = data.get("usage")
    return response, usage if isinstance(usage, dict) else None


class StreamAssembler:
    """Rebuilds content / tool_calls / finish_reason / usage from chat.completion.chunk events."""

    def __init__(self) -> None:
        self.parts: list[str] = []
        self.tool_calls: dict[int, dict[str, Any]] = {}
        self.finish_reason: str | None = None
        self.model: str | None = None
        self.usage: dict[str, Any] | None = None
        self.first_token_at: float | None = None
        self.first_chunk_at: float | None = None

    def feed(self, chunk: dict[str, Any], now: float) -> None:
        if self.first_chunk_at is None:
            self.first_chunk_at = now
        self.model = chunk.get("model") or self.model
        if isinstance(chunk.get("usage"), dict):
            self.usage = chunk["usage"]
        for choice in chunk.get("choices") or []:
            delta = choice.get("delta") or {}
            text = delta.get("content")
            token = bool(text) or bool(delta.get("reasoning_content")) or bool(delta.get("tool_calls"))
            if token and self.first_token_at is None:
                self.first_token_at = now
            if text:
                self.parts.append(text)
            for tc in delta.get("tool_calls") or []:
                idx = int(tc.get("index", len(self.tool_calls)))
                cur = self.tool_calls.setdefault(idx, {"id": None, "type": "function", "function": {"name": "", "arguments": ""}})
                if tc.get("id"):
                    cur["id"] = tc["id"]
                if tc.get("type"):
                    cur["type"] = tc["type"]
                fn = tc.get("function") or {}
                if fn.get("name"):
                    cur["function"]["name"] += fn["name"]
                if fn.get("arguments"):
                    cur["function"]["arguments"] += fn["arguments"]
            if choice.get("finish_reason"):
                self.finish_reason = choice["finish_reason"]

    def response(self) -> dict[str, Any]:
        return {
            "content": "".join(self.parts) if self.parts or not self.tool_calls else None,
            "tool_calls": [self.tool_calls[i] for i in sorted(self.tool_calls)] or None,
            "finish_reason": self.finish_reason,
            "model": self.model,
        }

    @property
    def ttft_at(self) -> float | None:
        return self.first_token_at if self.first_token_at is not None else self.first_chunk_at


async def _attempt_plain(client: Any, provider: Provider, body: dict[str, Any], result: CallResult) -> None:
    started = time.perf_counter()
    resp = await client.post(provider.url, json=body, headers=await provider.headers())
    text = resp.text
    result.total_ms = round((time.perf_counter() - started) * 1000.0, 1)
    result.status = resp.status_code
    result.retry_after = parse_retry_after(resp.headers)
    if resp.status_code >= 400:
        result.error = _truncate(text)
        return
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        result.error = _truncate(f"invalid JSON response: {exc}: {text}")
        return
    result.response, result.usage = parse_completion(data)


async def _attempt_stream(client: Any, provider: Provider, body: dict[str, Any], result: CallResult) -> None:
    body = {**body, "stream": True, "stream_options": {"include_usage": True}}
    started = time.perf_counter()
    async with client.stream("POST", provider.url, json=body, headers=await provider.headers()) as resp:
        result.status = resp.status_code
        result.retry_after = parse_retry_after(resp.headers)
        if resp.status_code >= 400:
            await resp.aread()
            result.total_ms = round((time.perf_counter() - started) * 1000.0, 1)
            result.error = _truncate(resp.text)
            return
        asm = StreamAssembler()
        async for line in resp.aiter_lines():
            line = line.strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            try:
                chunk = json.loads(payload)
            except json.JSONDecodeError:
                continue
            if isinstance(chunk, dict) and chunk.get("error"):
                result.error = _truncate(json.dumps(chunk["error"]))
                continue
            asm.feed(chunk, time.perf_counter())
    result.total_ms = round((time.perf_counter() - started) * 1000.0, 1)
    if asm.ttft_at is not None:
        result.ttft_ms = round((asm.ttft_at - started) * 1000.0, 1)
    result.response = asm.response()
    result.usage = asm.usage


async def call_candidate(
    client: Any,
    provider: Provider,
    candidate: Candidate,
    body: dict[str, Any],
    stream: bool = False,
    sleep: Sleep = asyncio.sleep,
) -> CallResult:
    """Call one candidate with retries; never raises."""
    result = CallResult(stream=stream, model=str(body.get("model") or candidate.model))
    if provider.mock:
        data, latency = mock_completion(body, candidate.id)
        result.status, result.attempts, result.total_ms = 200, 1, latency
        result.ttft_ms = round(latency * 0.3, 1) if stream else None
        result.response, result.usage = parse_completion(data)
        return result
    if client is None:
        result.attempts, result.error = 1, "httpx is not installed; install httpx or use --mock"
        return result

    max_attempts = max(0, candidate.retries) + 1
    for attempt in range(1, max_attempts + 1):
        result.attempts = attempt
        result.status, result.error, result.retry_after = 0, None, None
        result.response, result.usage, result.total_ms, result.ttft_ms = None, None, None, None
        started = time.perf_counter()
        try:
            runner = _attempt_stream if stream else _attempt_plain
            await asyncio.wait_for(runner(client, provider, body, result), timeout=candidate.timeout_seconds)
        except asyncio.TimeoutError:
            result.status, result.error = 0, f"timeout after {candidate.timeout_seconds:g}s"
            result.total_ms = round((time.perf_counter() - started) * 1000.0, 1)
        except Exception as exc:  # transport errors, auth/secret failures ...
            timeout_types = (httpx.TimeoutException,) if httpx is not None else ()
            prefix = "timeout" if timeout_types and isinstance(exc, timeout_types) else type(exc).__name__
            result.status, result.error = 0, _truncate(f"{prefix}: {exc}")
            result.total_ms = round((time.perf_counter() - started) * 1000.0, 1)
        if not is_retryable(result.status) or attempt == max_attempts:
            break
        await sleep(backoff_delay(attempt, result.retry_after))
    return result


class Dispatcher:
    """Holds the shared HTTP client and per-candidate semaphores (per event loop)."""

    def __init__(self, stream: bool = False, mock: bool = False, client: Any = None, sleep: Sleep = asyncio.sleep):
        self.stream = stream
        self.mock = mock
        self._client = client
        self._own_client = client is None
        self._sleep = sleep
        self._semaphores: dict[tuple[int, str], asyncio.Semaphore] = {}
        self._providers: dict[str, Provider] = {}

    def _get_client(self) -> Any:
        if self.mock:
            return None
        if self._client is None and httpx is not None:
            self._client = httpx.AsyncClient(
                timeout=httpx.Timeout(None, connect=30.0),
                limits=httpx.Limits(max_connections=200, max_keepalive_connections=50),
                follow_redirects=False,
            )
        return self._client

    def _semaphore(self, candidate: Candidate) -> asyncio.Semaphore:
        key = (id(asyncio.get_running_loop()), candidate.id)
        sem = self._semaphores.get(key)
        if sem is None:
            sem = self._semaphores[key] = asyncio.Semaphore(candidate.max_concurrency)
        return sem

    def provider(self, candidate: Candidate) -> Provider:
        p = self._providers.get(candidate.id)
        if p is None:
            p = self._providers[candidate.id] = build_provider(candidate, mock=self.mock)
        return p

    async def call(self, candidate: Candidate, neutral_body: dict[str, Any], correlation_id: str = "") -> CallResult:
        body = build_candidate_body(neutral_body, candidate)
        try:
            provider = self.provider(candidate)
        except Exception as exc:
            return CallResult(stream=self.stream, attempts=1, error=_truncate(f"{type(exc).__name__}: {exc}"), model=candidate.model)
        async with self._semaphore(candidate):
            with candidate_span(candidate, correlation_id) as span:
                result = await call_candidate(self._get_client(), provider, candidate, body, self.stream, self._sleep)
                span.finish(result.status, result.total_ms, result.attempts, result.error)
        return result

    async def fan_out(
        self, neutral_body: dict[str, Any], candidates: list[Candidate], correlation_id: str = ""
    ) -> list[tuple[Candidate, CallResult]]:
        results = await asyncio.gather(*(self.call(c, neutral_body, correlation_id) for c in candidates))
        return list(zip(candidates, results))

    async def aclose(self) -> None:
        if self._own_client and self._client is not None:
            await self._client.aclose()
            self._client = None
