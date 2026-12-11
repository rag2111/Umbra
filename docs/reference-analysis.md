# Reference analysis: `rag2111/fireworks-shadow-eval`

> Source: <https://github.com/rag2111/fireworks-shadow-eval> (branch `master`, commit `4e3f693`, "first commit").
> Analysed file by file before UMBRA was designed. Every capability listed here is mapped to its UMBRA
> equivalent in the [capability matrix](#capability-matrix-reference--umbra) at the end of this page.

## 1. Purpose

The reference repo is a customer-demo kit that proves, **on the customer's own traffic and data**, that
open-weight models served by **Fireworks AI on Microsoft Foundry** (`FW-*` catalog models) can match the
customer's current frontier model on quality with lower latency and cost. It is Fireworks-on-Foundry
specific: shadow candidates are always Foundry deployments of Fireworks catalog models.

## 2. Repository layout

| Path | Content |
|---|---|
| `infra/*.tf` | Terraform (azurerm + azapi): RG, new-generation Foundry resource + project + deployments (primary, judge, `FW-*` shadows), APIM (new **or** existing), Event Hubs, role assignments. Flat layout (no modules): `main.tf`, `apim.tf`, `foundry.tf`, `variables.tf`, `outputs.tf`, `versions.tf`, `.terraform.lock.hcl` |
| `infra/terraform.tfvars.example` | All settings: primary model, Fireworks models, judge, APIM mode, sampling |
| `infra/policies/*.xml` | APIM policies and policy fragments (see §4) |
| `tools/check_readiness.py` | Pre-deployment readiness check driven by the tfvars |
| `tools/render_policies.py` (+ test) | Renders and validates final policy XML, including APIM's single-policy `<backend>` constraint, so it can be pasted into an existing APIM |
| `tools/tf_static_check.py`, `tools/tfvars_lite.py` | Offline consistency check of the Terraform code; a minimal tfvars parser (no `terraform` binary needed) |
| `config/pricing.yaml` | USD per 1M tokens (input, cached input, output) + aliases |
| `config/deployments.json`, `config/shadow-models.json` | Written from Terraform outputs; map deployment name → catalog model (pricing) and shadow list (emulator) |
| `client-app/customer_app.py` (+ test) | Emulates the customer's app: replays a dataset through APIM |
| `client-app/convert_dataset.py` | Converts a customer CSV or chat-log JSONL into the dataset format |
| `client-app/datasets/contoso_support.jsonl` | 16-request sample (FAQ ES/EN, calculations, JSON extraction, classification, summary, drafting, guardrail, multi-turn) |
| `evaluator/collect.py` | Reads traces from Event Hubs into SQLite (`data/traces.db`) |
| `evaluator/common.py` | `.env` loader, SQLite schema, pricing lookup, `<think>` stripping, percentile |
| `evaluator/judge.py` | LLM-as-judge (Foundry / Azure OpenAI / OpenAI / mock) + deterministic hard checks |
| `evaluator/scoreboard.py` | Scoreboard: console (rich), HTML, CSV, JSON |
| `emulator/mock_gateway.py` | Local emulator of gateway + models for an Azure-free pipeline test |
| `scripts/*.sh` | `check-readiness.sh`, `deploy.sh`, `write-env.sh`, `run-demo.sh`, `local-dry-run.sh`, `destroy.sh` |
| `docs/guide.html`, `docs/dataset-guide.html`, `docs/evaluation-guide.html`, `docs/sample-scoreboard-emulator.html` | Static visual guides and a sample report |
| `.env.example`, `requirements.txt` | Settings and Python deps (`requests`, `pyyaml`, `rich`, `azure-eventhub`, …) |

## 3. Architecture

```
 Customer app ──► APIM  customer-llm API ──────────────────────► Foundry: primary deployment (e.g. gpt-5.4)
 (unchanged SDK,    │  inbound: llm-shadow-fanout                  (managed identity, keyless)
  new endpoint)     │    └─ send-one-way-request × N ──► APIM fireworks-openweight API ──► Foundry: FW-* deployments
                    │                                    (shadow, same correlation id)
                    └─ outbound: llm-trace-log ─┐               outbound: llm-trace-log ─┐
                                                ▼                                         ▼
                                         Event Hubs "llm-traces" (1 JSON trace per call)
                                                │
                  evaluator/collect.py ──► SQLite ──► judge.py (LLM-as-judge) ──► scoreboard.py
```

* **Keyless**: Foundry local auth disabled; APIM calls Foundry with its system-assigned managed identity
  (*Cognitive Services User*); the judge uses the operator's `az login` token.
* **Two APIM APIs**: `customer-llm` (path `/openai`, fronts the primary deployment) and
  `fireworks-openweight` (path `/fireworks`, facade over the `FW-*` deployments, OpenAI v1 API).
* **Scenario A** (new APIM, BasicV2) and **Scenario B** (existing APIM: Terraform adds only named values,
  logger, backend, the `fireworks-openweight` API and three policy fragments; the operator adds four
  `include-fragment` lines to the customer's API).
* **External primary**: `primary_model.source = "external"` keeps the customer's existing endpoint.

## 4. How traffic is shadowed

Policy fragment **`llm-shadow-fanout`** (inbound of the customer's LLM API, before any body rewrite):

1. Captures the body with `preserveContent: true` (`llmReqBody`), uses `context.RequestId` as the
   correlation id, detects `stream`, resolves the model from the `deployment-id` route parameter or `model`.
2. Decides whether to mirror: only `x-llm-trace-kind = primary`; `x-shadow-skip: true|1` disables,
   `x-shadow-force: true|1` forces; otherwise `rate > Random.Next(100)` with named value `shadow-sample-rate`.
3. Builds a **provider-neutral body**: drops `stream`, `stream_options`, `store`, `metadata`,
   `service_tier`, `prediction`, `modalities`, `audio`, `data_sources`, `user_security_context`,
   `reasoning_effort`, `verbosity`, `prompt_cache_key`, `safety_identifier`, `web_search_options`,
   `logit_bias`; maps `max_completion_tokens` → `max_tokens` and role `developer` → `system`.
4. Renders one **`send-one-way-request mode="new"`** per shadow model (template `shadow-call.xml`,
   placeholders `__ALIAS__`, `__MODEL_ID__`, `__TIMEOUT__`, `__FIREWORKS_PATH__`, `__EXTRA_B64__`,
   `__MIN_MAX_TOKENS__`). Each call targets the gateway's **own** `/fireworks/v1/chat/completions`
   (self-call, because `send-one-way-request` cannot capture responses), with headers
   `x-shadow-correlation-id`, `x-shadow-alias`, `x-shadow-primary-model`, `x-eval-item-id`, `x-client-app`,
   a shadow subscription key, the deployment as `model`, merged `extra_body` (base64 JSON) and a
   `max_tokens` floor (`min_max_tokens`) so reasoning models have room to think.

The client never waits; a failing shadow never affects the customer response. Shadow calls are never streamed.

## 5. How responses are captured

Fragment **`llm-trace-log`** (outbound of every LLM API) emits one JSON record (`schema: llm-trace/v1`)
per call via **`log-to-eventhub`** (logger `eval-logger`, partition key = correlation id):
`kind` (primary | shadow | direct | judge), `correlationId`, `requestId`, `timestamp`, `gateway`, `api`,
`operation`, `model`, `alias`, `primaryModel`, `responseModel`, `evalItemId`, `clientApp`, `statusCode`,
`stream`, `backendLatencyMs` (from the `llmBackendStartTicks` timer set at the end of inbound),
`gatewayLatencyMs`, `usage`, `finishReason`, `request` (primary only, truncated at 60k chars),
`requestTruncated`, `content` (60k), `reasoningChars`, `toolCalls` (20k), `error` (4k when status ≥ 400).
`llm-trace-error` does the same in `on-error`. APIM caps Event Hubs messages at 200 KB; streamed
responses are logged without body.

`collect.py` reads the hub into SQLite tables `traces`, `judgments`, `dataset`; joins are by correlation id.

## 6. How the judge works

* Providers: `foundry` (`/openai/v1/chat/completions`, keyless via `az account get-access-token`
  cached 45 min, or `api-key`), `azure` (deployment route + api-version), `openai`, and `mock`
  (word-overlap F1 heuristic; numbers that differ cap the score at 2 — pipeline tests only).
* Judge calls carry `x-shadow-skip: true` and `x-llm-trace-kind: judge` so they are never mirrored.
* Rubric (system prompt): impartial evaluator; EXPECTED answer (ground truth) wins over the
  REFERENCE (production) answer; judge substance (correctness, completeness, compliance with system prompt
  / format / language, safety), ignore style; **integer 1–5 scale**; returns `{"score", "reasons"}`
  via `response_format: json_object`; optional `JUDGE_TEMPERATURE`.
* Prompt: conversation (truncated to 12k+12k chars), requested output format, expected, reference,
  candidate (+ tool calls).
* Primary answers are graded only when an expected answer exists; otherwise production is the baseline.
* **Deterministic hard checks** cap the score at 2 and force FAIL: empty answer, `finish_reason = length`,
  invalid JSON when `response_format` asks for JSON, different tool name set than production.
* `PASS_THRESHOLD` (default 4/5); 4 retries with `retry-after` / exponential backoff on 429/5xx; thread
  pool (`--workers`, `JUDGE_WORKERS`), `--limit`, `--rejudge`.

## 7. Scores, latency and cost

| Metric | Formula in the reference |
|---|---|
| p50 / p95 / mean latency | Backend latency of successful, non-streamed calls; linear-interpolated percentile |
| Δp50 vs prod | Median of paired (shadow − production) latency over the same correlation ids |
| Faster share | Share of paired calls where the shadow was faster |
| tok/s | Median of `completion_tokens / (backend_ms/1000)` |
| Cost per call | `(uncached_in × input + cached_in × cached_input + out × output) / 1e6`, price by model → alias → deployment map → longest prefix |
| $/1k calls | mean cost × 1000 |
| Saving | `1 − Σ shadow cost / Σ production cost` over paired requests |
| Pass rate | judged passes / (judged + failed shadow calls) — errors count as failures |
| Recommendation | Cheapest model with pass rate ≥ `TARGET_PASS_RATE` (0.9) and success ≥ 98% → **BEST VALUE**; fastest qualifying → **FASTEST** |
| Unpriced models | Listed as a warning |

## 8. Scoreboard layout

Light-theme HTML: title + meta line (generated, judge, quality bar, currency, latency definition), a mock
judge warning, a recommendation banner, a **card grid** (one per model: role, name, pass rate with judged
count and average score, p50/p95, cost per 1k + saving, latency and cost bars, calls / success / tok/s /
Δp50 / faster share, badge), and a **call-by-call matrix** (rows = requests with expandable question,
production answer and expected answer; columns = shadow models with PASS/FAIL, score, latency (% vs prod),
cost, expandable answer, judge reasons and failed checks). Also `calls.csv`, `scoreboard.json` and a
rich console table.

## 9. Scripts and parameters

| Script | Parameters | What it does |
|---|---|---|
| `check-readiness.sh` → `tools/check_readiness.py` | `--tfvars`, `--subscription`, `--location`, `--register`, `--wait`, `--json <file>` | Sign-in & subscription; providers `Microsoft.CognitiveServices`, `Microsoft.ApiManagement`, `Microsoft.EventHub` (register with `--register`); subscription feature **`Fireworks.EnableDeploy`** (register, poll up to 40 min, re-register provider); role on subscription (Owner, or Contributor + UAA); every requested model in the region catalog (`az cognitiveservices model list`): format, version, SKU, retirement, capacity ≤ max; quota per pool (`az cognitiveservices usage list`) vs summed requested capacity; full Fireworks catalog and quota tables; EU Data Boundary warning; Data Zone US-only check. Exit 0 ready / 1 blocking / 2 no CLI. `READINESS_FIXTURES` replays saved JSON for offline tests |
| `deploy.sh` | — | readiness check → `terraform init/apply` → `write-env.sh` |
| `write-env.sh` | — | Writes `.env` (gateway URL, `demo-client` key, Event Hubs listen string, judge settings) and `config/*.json` from Terraform outputs |
| `run-demo.sh` | `--concurrency N`, `--repeat N` (forwarded) | client app → collect → judge → scoreboard |
| `local-dry-run.sh` | — | mock gateway + client + collect + mock judge + scoreboard into `reports/local-dry-run/` |
| `destroy.sh` | — | `terraform destroy` + purge the soft-deleted Foundry resource |
| `customer_app.py` | `--concurrency`, `--repeat`, dataset file, `APP_TOKEN_LIMIT_PARAM` | Replays dataset via REST or SDK; translates token limits to `max_completion_tokens`; sets `x-eval-item-id` |
| `convert_dataset.py` | `<input.csv/jsonl> <output.jsonl>` | CSV / chat-log → dataset JSONL (`expected` optional) |
| `judge.py` | `--db`, `--rejudge`, `--workers`, `--limit` | see §6 |
| `scoreboard.py` | `--db`, `--judge-model`, `--target-pass`, `--out` | see §7–8 |

## 10. Limits stated by the reference

Not validated on a live subscription; streaming shadows not supported; 200 KB Event Hubs cap / 60k
truncation; only `chat/completions` mirrored; list prices; judge bias (use a judge that differs from
production); Fireworks on Foundry is excluded from the EU Data Boundary; Fireworks adaptive rate limits
cause 429s under bursts.

## Capability matrix (reference → UMBRA)

| Reference capability | UMBRA equivalent (generalised) |
|---|---|
| Shadow fan-out in APIM (`send-one-way-request`) | `infra/terraform/policies/umbra-shadow-capture.xml`: kept as **mode `apim-fanout`**, plus default **mode `eventhub`** (`log-to-eventhub` → Shadow Dispatcher) so candidates outside Azure (Fireworks direct, Baseten, self-hosted) can be called with per-provider retries/concurrency |
| Sampling, `x-shadow-skip` / `x-shadow-force`, kind guard | Same headers renamed `x-umbra-skip` / `x-umbra-force` (old names still honoured), named value `umbra-sampling-percent` |
| Provider-neutral body normalisation, `min_max_tokens`, `extra_body` | Same list in the policy **and** per-candidate `request_overrides` / `min_max_tokens` / `drop_params` in the dispatcher |
| Trace record `llm-trace/v1` | `umbra-capture/v1` (superset; `llm-trace/v1` records are still accepted by the evaluators) |
| Keyless Foundry via managed identity | Kept (dispatcher + APIM MI), API keys for non-Azure providers in Key Vault |
| New or existing APIM | `apim.mode = new | existing` |
| External primary endpoint | `production.type = external` (base_url + Key Vault secret) |
| Readiness check (`Fireworks.EnableDeploy`, providers, roles, catalog, quota, EU boundary, Data Zone) | `umbra preflight` / `check permissions|apim|foundry|quota|provider`, `provider register` — Bash + PowerShell, `az` only |
| Offline Terraform check, policy renderer + single-backend check | `terraform validate` in CI + `umbra policy render` (Bash/PS) and evaluator unit test for policy rendering |
| Pricing (input / cached / output, aliases, prefix lookup) | `pricing` block per model in `umbra.config.yaml` (+ `cached_input_per_1m`, `per_hour`) |
| LLM judge (foundry / azure / openai / mock), retries, workers, limit, rejudge | `judge.type = foundry | azure | openai | mock`, retries, `--workers`, `--limit`, `--rejudge`; 1–10 multi-criterion rubric + pairwise + position-bias swap |
| Hard checks (empty, truncated, invalid JSON, tool mismatch) | Deterministic metrics with the same rules (score cap configurable, default 2/10 × … see evaluator docs) |
| `<think>` stripping | Kept |
| Pass rate / BEST VALUE / FASTEST | Kept (pass rate, badges) + quality index, recommendation badges |
| Paired Δp50, faster share, tok/s, saving | Kept in `results.json` and scoreboard |
| Scoreboard HTML / CSV / JSON / console | Shared branded template + `results.json` + CSV export + console table, identical for Python and .NET |
| Client app (concurrency, repeat, token-limit param, item id header) | Emulator (Python + .NET): concurrency, rate, repeat, jitter, `--direct`, `--token-limit-param` |
| Mock gateway / local dry run | `emulator --dry-run` (no Azure at all) |
| Dataset converter | `emulator convert` (CSV / chat-log JSONL → UMBRA dataset) |
| Visual guides | GitHub Pages site under `docs/` |
| `deploy.sh`, `write-env.sh`, `run-demo.sh`, `local-dry-run.sh`, `destroy.sh` | `umbra deploy`, `umbra env`, `umbra smoke` + `umbra evaluate`, `umbra demo --dry-run`, `umbra destroy` |
