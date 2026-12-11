"""Live traffic emulator: replays a dataset through APIM (or production Foundry directly)."""
from __future__ import annotations

import json
import os
import random
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

from .common import request_body
from .status import Status

COGNITIVE_SCOPE = "https://cognitiveservices.azure.com"


class RateLimiter:
    def __init__(self, rps: float | None):
        self.interval = 1.0 / rps if rps and rps > 0 else 0.0
        self.lock = threading.Lock()
        self.next_at = 0.0

    def wait(self) -> None:
        if not self.interval:
            return
        with self.lock:
            now = time.monotonic()
            at = max(now, self.next_at)
            self.next_at = at + self.interval
        delay = at - time.monotonic()
        if delay > 0:
            time.sleep(delay)


def az_token() -> str:
    cmd = ["az", "account", "get-access-token", "--resource", COGNITIVE_SCOPE, "--query", "accessToken", "-o", "tsv"]
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, check=True, shell=os.name == "nt")
    except (OSError, subprocess.CalledProcessError) as e:
        raise RuntimeError("--direct needs 'az login' (keyless Entra ID token for Cognitive Services)") from e
    return res.stdout.strip()


def target_url(cfg: dict, endpoint: str | None, direct: bool, api_version: str | None) -> str:
    prod = cfg.get("production") or {}
    dep = str(prod.get("deployment_name") or prod.get("model_name") or "")
    ver = api_version or str(prod.get("api_version") or "2024-10-21")
    if direct:
        if prod.get("type") == "external" and prod.get("base_url"):
            return str(prod["base_url"]).rstrip("/") + "/chat/completions"
        account = prod.get("foundry_account_name")
        if not account:
            raise RuntimeError("--direct needs production.foundry_account_name")
        return f"https://{account}.openai.azure.com/openai/deployments/{dep}/chat/completions?api-version={ver}"
    if not endpoint:
        raise RuntimeError("--endpoint is required (APIM base URL including the API path), or use --direct")
    if "/chat/completions" in endpoint:
        return endpoint
    return f"{endpoint.rstrip('/')}/deployments/{dep}/chat/completions?api-version={ver}"


def run_live(cfg: dict, cases: list[dict], *, endpoint: str | None, api_key_env: str, direct: bool,
             concurrency: int, rate: float | None, repeat: int, jitter_ms: tuple[int, int], limit: int | None,
             token_param: str, api_version: str | None, out_dir: Path, status: Status, timeout: float = 120.0,
             seed: int = 42) -> Path:
    url = target_url(cfg, endpoint, direct, api_version)
    sel = cases[: limit] if limit else cases
    jobs = [(case, rep) for rep in range(repeat) for case in sel]
    status.start("live", len(jobs), ["production"])
    run_id = "emu-" + datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    out_dir.mkdir(parents=True, exist_ok=True)
    log_path = out_dir / f"{run_id}.jsonl"
    log_lock = threading.Lock()
    limiter = RateLimiter(rate)
    rng = random.Random(seed)
    jitters = [rng.uniform(jitter_ms[0], jitter_ms[1]) / 1000.0 if jitter_ms[1] > 0 else 0.0 for _ in jobs]
    token: dict[str, str] = {}
    key = os.environ.get(api_key_env or "UMBRA_API_KEY")
    if not direct and not key:
        print(f"[emulator] warning: {api_key_env} is not set; calling without api-key", file=sys.stderr)
    counter = {"n": 0}

    def one(idx: int):
        case, rep = jobs[idx]
        if jitters[idx]:
            time.sleep(jitters[idx])
        limiter.wait()
        corr = str(uuid.uuid4())
        headers = {"Content-Type": "application/json", "x-umbra-case-id": str(case.get("id")),
                   "x-umbra-correlation-id": corr, "x-eval-item-id": str(case.get("id")),
                   "x-client-app": "umbra-emulator"}
        if direct:
            if "t" not in token:
                token["t"] = az_token()
            headers["Authorization"] = "Bearer " + token["t"]
        elif key:
            headers["api-key"] = key
        body = json.dumps(request_body(case, token_param=token_param)).encode("utf-8")
        t0 = time.perf_counter()
        status_code, err, usage, preview = 0, None, None, None
        try:
            req = urllib.request.Request(url, data=body, headers=headers, method="POST")
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status_code = resp.status
                data = json.loads(resp.read().decode("utf-8"))
                usage = data.get("usage")
                msg = ((data.get("choices") or [{}])[0].get("message") or {})
                preview = (msg.get("content") or json.dumps(msg.get("tool_calls")) or "")[:160]
        except urllib.error.HTTPError as e:
            status_code = e.code
            err = e.read().decode("utf-8", "replace")[:300]
        except Exception as e:  # noqa: BLE001
            err = f"{type(e).__name__}: {e}"
        ms = (time.perf_counter() - t0) * 1000.0
        ok = 200 <= status_code < 300
        status.record("production", ok, ms)
        rec = {"timestamp": datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
               "case_id": case.get("id"), "repetition": rep, "correlation_id": corr, "status": status_code,
               "latency_ms": round(ms, 1), "usage": usage, "error": err, "preview": preview}
        with log_lock:
            counter["n"] += 1
            with log_path.open("a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            mark = "ok " if ok else "ERR"
            print(f"[{counter['n']:>5}/{len(jobs)}] {mark} {status_code:>3} {ms:8.0f} ms  {case.get('id')}#{rep}"
                  + (f"  {err[:80]}" if err else ""), flush=True)

    with ThreadPoolExecutor(max_workers=max(1, concurrency)) as ex:
        list(ex.map(one, range(len(jobs))))
    status.finish()
    s = status.snapshot()["models"]["production"]
    print(f"[emulator] done: {s['ok']} ok, {s['errors']} errors; p50 {s['p50']} ms, p95 {s['p95']} ms; log {log_path}")
    return log_path
