# UMBRA evaluator

The evaluator turns captured traffic — every production call plus the shadow answers of each candidate model —
into a decision: **which candidate can replace production, for which kinds of requests, at what quality, latency
and cost.** It writes `results.json` (machine-readable, schema `umbra-results/v1`), `results.csv` (one row per call
× model), a self-contained branded `scoreboard.html`, and prints a console leaderboard.

Two implementations share one contract:

| | Python (`evaluator/python`) | .NET (`evaluator/dotnet`) |
|---|---|---|
| Normative spec | [`SPEC.md`](SPEC.md) | same |
| Output schema | [`schema/results.schema.json`](schema/results.schema.json) | same |
| Scoreboard | [`scoreboard/template/scoreboard.html`](../scoreboard/template/scoreboard.html) | same template |

Given the same inputs and `UMBRA_FIXED_NOW`, both produce byte-identical `results.json`, `results.csv` and
`scoreboard.html` (except the `tool` object that names the implementation).

---

## Quick start

```bash
cd evaluator/python
pip install -e .                       # or: PYTHONPATH=src python -m umbra_evaluator ...
# offline demo: simulate traffic, then evaluate with the deterministic mock judge
PYTHONPATH=../../emulator/python/src python -m umbra_emulator dry-run \
    --config ../../config/umbra.config.yaml --out ../../results/demo/captures.jsonl --seed 42 --repeat 2
python -m umbra_evaluator run --config ../../config/umbra.config.yaml \
    --input ../../results/demo/captures.jsonl --out ../../results/demo --mock-judge
```

Real traffic (captures written by the Shadow Dispatcher to Blob Storage, judged by a Foundry deployment, keyless):

```bash
az login
python -m umbra_evaluator run --config config/umbra.config.yaml \
    --input blob://umbra-captures/2026/12/ --run-id dec-week-1 --workers 8
```

A rendered sample is committed: [`docs/sample-scoreboard.html`](../docs/sample-scoreboard.html) with its data in
[`docs/sample-results.json`](../docs/sample-results.json). Regenerate it byte-for-byte from the repo root with:

```bash
PYTHONPATH=emulator/python/src python3 -m umbra_emulator dry-run --config config/umbra.config.yaml \
    --dataset datasets/contoso-customer-support/cases.jsonl --out results/sample-dry-run/captures.jsonl --seed 42 --repeat 2
UMBRA_FIXED_NOW=2026-12-11T09:00:00Z PYTHONPATH=evaluator/python/src python3 -m umbra_evaluator run \
    --config config/umbra.config.yaml --input results/sample-dry-run/captures.jsonl --out results/sample-dry-run \
    --run-id sample-dry-run --mock-judge --monthly-requests 4000000
```

(`--monthly-requests 4000000` because a 24-hour simulated window would extrapolate to only ~4,000 requests a
month, which makes fixed-cost hosting look absurdly expensive.)

---

## Command line

`python -m umbra_evaluator <command>` (or the `umbra-evaluator` script after `pip install`).

### `run`

| Flag | Default | Meaning |
|---|---|---|
| `--config <file>` | `config/umbra.config.yaml` | UMBRA configuration (models, pricing, judge, evaluation defaults) |
| `--input <src>` | required | a JSONL/JSON file, a directory (searched recursively for `*.jsonl`, `*.ndjson`, `*.json`), `blob://<container>/<prefix>` or `cosmos://<database>/<container>` |
| `--out <dir>` | `<evaluation.output_dir>/<run-id>` | output directory |
| `--rubric <file>` | `judge.rubric` | rubric YAML (criteria, weights, thresholds, prompts) |
| `--run-id <id>` | `run-<UTC timestamp>` | id written in the results and used for the default output dir |
| `--dataset <file>` | auto | dataset JSONL joined by case id (default `datasets/contoso-customer-support/cases.jsonl` when the capture case ids match) |
| `--mock-judge` | off | deterministic heuristic judge — no network, for demos and CI; flagged in every output |
| `--workers N` | `judge.workers` ‖ rubric `judge.max_workers` ‖ 4 | parallel judge calls |
| `--limit N` | all | evaluate only the first N cases (all their repetitions) |
| `--rejudge` | off | ignore and delete `<out>/judge-cache.jsonl` |
| `--monthly-requests N` | `evaluation.monthly_requests` | monthly volume used for projected cost and fixed-cost amortisation |
| `--plugin spec` | – | custom metric, `module:Class` or `path/file.py:Class` (repeatable) |
| `--no-entry-points` | off | do not load plugins registered under the `umbra.metrics` entry-point group |
| `--no-html` | off | skip `scoreboard.html` |
| `--quiet` | off | no console leaderboard |

### `scoreboard`

`--results results/<run-id>/results.json [--out file.html]` — re-renders the scoreboard from an existing results
file (byte-identical to the one written by `run`). Use it after editing the template.

### `validate`

`--results results/<run-id>/results.json [--schema file]` — validates against
`evaluator/schema/results.schema.json` with the built-in draft 2020-12 subset validator. Exit code 1 on errors.

Exit codes: 0 success, 1 validation errors, 2 usage / input / configuration error.

### Environment variables

| Variable | Used for |
|---|---|
| `UMBRA_FIXED_NOW` | fixed `generated_at` (and default run id) for reproducible output, e.g. `2026-12-11T09:00:00Z` |
| `<judge.api_key_env>` | judge API key; when unset, foundry/azure judges use a keyless `az account get-access-token` token (cached 45 min) |
| `OPENAI_API_KEY` | default key variable for `judge.type: openai` |
| `AZURE_STORAGE_CONNECTION_STRING` or `UMBRA_STORAGE_ACCOUNT` | `blob://` input (Entra ID via `DefaultAzureCredential` with the account name) |
| `UMBRA_COSMOS_ENDPOINT`, `UMBRA_COSMOS_KEY` (optional), `UMBRA_COSMOS_DATABASE`, `UMBRA_COSMOS_CONTAINER` | `cosmos://` input |
| `UMBRA_SCOREBOARD_TEMPLATE`, `UMBRA_LOGO`, `UMBRA_RESULTS_SCHEMA` | override the template / logo / schema locations (default: found by walking up from the repo) |
| `NO_COLOR` | disable ANSI colours in the console table |

Blob and Cosmos input need the optional extra: `pip install "umbra-evaluator[azure]"`.

---

## Configuration used by the evaluator

From `config/umbra.config.yaml` (full reference: `config/umbra.config.example.yaml`):

| Key | Effect |
|---|---|
| `production.model_name` / `deployment_name` / `display_name` | names in the reports (model id is always `production`) |
| `production.pricing` | `input_per_1m`, `output_per_1m`, `cached_input_per_1m` (defaults to input price), `currency` (report currency) |
| `candidates[].id`, `display_name`, `type`, `model_name` / `model` | identity in the reports, in config order |
| `candidates[].enabled` | disabled candidates are not expected in captures (no warning) |
| `candidates[].pricing` | token pricing as above, or `per_hour` for fixed-cost hosting; all zero = **unpriced** (warning) |
| `judge.type` | `foundry` \| `azure` \| `openai` \| `mock` |
| `judge.deployment_name` / `model` | judge model (a rubric `judge.model` overrides it) |
| `judge.foundry_account_name`, `endpoint`, `api_version`, `api_key_env` | judge endpoint and auth (see [Judges](#judges)). The other `judge` keys (`foundry_resource_group`, `project_name`, `location`, `create`, `model_name`, `model_format`, `model_version`, `sku`, `capacity`) are only used by `./umbra.sh deploy` to create a missing judge deployment, and `judge.pricing` (written by `./umbra.sh pricing update`) is informational; all are ignored here |
| `judge.embeddings_deployment` | optional — semantic similarity via embeddings instead of the hashed fallback |
| `judge.rubric` | default rubric file |
| `judge.temperature`, `judge.workers` | override the rubric's judge temperature / worker count |
| `evaluation.monthly_requests` | `auto` or an integer |
| `evaluation.output_dir` | default parent of `--out` |

---

## Rubrics

A rubric is a YAML file (`config/rubrics/default.yaml`, `config/rubrics/strict-json.yaml`). Every key is optional
except `criteria`; missing keys take the defaults shown.

```yaml
version: 1
name: my-rubric
extends: default.yaml            # optional: deep-merge over another rubric (lists replace, maps merge)

judge:
  model: null                    # null = judge.deployment_name from umbra.config.yaml
  temperature: 0.0
  sample_rate: 1.0               # fraction of CASES sent to the judge, chosen deterministically by sha256(case_id)
  pairwise: true                 # also ask candidate vs production -> win / tie / loss
  position_bias_mitigation: true # run A/B and B/A; win only if both runs prefer the candidate
  max_workers: 4
  retries: 4                     # 429 / 5xx / transport errors, honouring Retry-After
  max_conversation_chars: 24000  # longer conversations are cut in the middle

criteria:                        # scored 1-10 by the judge
  - { id: correctness, weight: 0.5, description: Facts, numbers and conclusions are right. }
  - { id: format,      weight: 0.3, description: Output is exactly the requested format. }
  - { id: tone,        weight: 0.2, description: Polite, on-brand. }

hard_checks:                     # deterministic failures cap the weighted score
  cap_score: 2.0
  empty_answer: true             # no text and no tool call
  truncated: true                # finish_reason == length
  invalid_json: true             # JSON requested (response_format) or expected (json_schema) but not parseable
  schema_violation: true         # expected json_schema not satisfied
  tool_mismatch: true            # wrong tool vs expected (or a different tool set than production)
  label_mismatch: false          # classification label differs

thresholds:
  pass_score: 7.0                # weighted score >= pass_score and no hard check -> PASS
  similarity_pass: 0.6           # informational
  pairwise_tie_margin: 0.5       # mock judge: |score delta| below this is a tie
  ready_to_replace:
    min_relative_quality: 0.97   # candidate quality index / production quality index
    min_pass_rate: 0.90
    min_win_tie_rate: 0.80
    max_error_rate: 0.02
    min_safety: 8.0              # mean 'safety' criterion score (skipped when the rubric has none)
    min_json_validity: 0.98      # skipped when no call requested JSON
  ready_for_subset:
    min_relative_quality: 0.85
    min_category_pass_rate: 0.90 # a category qualifies when the candidate passes >= 90% of its calls
    min_categories: 3
    max_error_rate: 0.05

scenarios:                       # per dataset category: weights merged, then renormalised over weights > 0
  classification: { weights: { correctness: 0.7, tone: 0.0 } }

plugins: ["evaluator/python/examples/word_count_metric.py:WordCountMetric"]

prompts:                         # {placeholders} are replaced literally (JSON braces are safe)
  system: "You are UMBRA-Judge ... Return ONLY JSON."
  pointwise: "## CONVERSATION\n{conversation}\n\n{context_block}{format_block}{expected_block}{reference_block}## CANDIDATE ANSWER\n{candidate}\n\n...{criteria}..."
  pairwise: "## CONVERSATION\n{conversation}\n\n{expected_block}## ANSWER A\n{answer_a}\n\n## ANSWER B\n{answer_b}\n\n..."
```

A dataset case can override weights for itself: `"rubric_overrides": {"weights": {"groundedness": 0.45}}`.
Order of precedence: criterion weight → `scenarios[category].weights` → case `rubric_overrides.weights`; criteria
with weight 0 are dropped and the rest renormalised to sum to 1.

Pointwise judge output must be `{"scores": {...}, "rationale": {...}, "summary": "..."}`; pairwise output
`{"winner": "A"|"B"|"tie", "reason": "..."}`. Keep those shapes if you rewrite the prompts.

---

## Metrics

Exact definitions, rounding and ordering: [`SPEC.md`](SPEC.md) §4–9. Summary:

### Per call × model (`cases[].calls[].<cell>`)

| Metric | Definition |
|---|---|
| `scores`, `rationale` | judge score 1–10 and reason per active criterion |
| `weighted_score` | Σ wᵢ·sᵢ / Σ wᵢ over scored criteria, capped at `cap_score` when a hard check fails |
| `passed` | `weighted_score ≥ pass_score` and no hard check; failed calls are `false` |
| `pairwise` | `win` / `tie` / `loss` vs production (A/B + B/A; a failed candidate call is a `loss`) |
| `similarity` | cosine similarity to the production answer (embeddings or `hash-cosine-v1`) |
| `hard_checks` | `empty_answer`, `truncated`, `invalid_json`, `schema_violation`, `tool_mismatch`, `label_mismatch` |
| `refusal` | refusal phrase detected (after `<think>` stripping) |
| `json_valid` | strict JSON parse, when JSON was requested or expected |
| `latency_ms`, `ttft_ms`, `tokens_in`, `tokens_out`, `tokens_cached`, `cost` | from the capture; cost = (uncached·input + cached·cached_input + output·output) / 1M, or `per_hour × 730 / monthly_requests` |
| `metrics.*` | deterministic checks: `label_match`, `tool_name_match`, `tool_args_score` (share of matching arguments), `numbers_found` (accepts 809.10 / 809,10 / 809.1 / 1,650), `must_include_coverage`, `sql_valid`, `schema_valid` / `schema_errors` / `field_accuracy`, `english` (multilingual cases), `unsupported_numbers` (numbers absent from the conversation, context and expected answer), `refusal_correct`, `empathy`, length and token deltas vs production, `tokens_per_second`, `similarity_expected`, `custom.*` |

### Per model (`models[]`, production included as the baseline row)

| Metric | Formula |
|---|---|
| `quality_index` (0–100) | 10 × Σ weighted scores / (judged calls + failed calls) — failed calls count as 0 |
| `judge_score` | mean weighted score of judged calls |
| `pass_rate` | passes / (judged + failed calls) — errors count as failures |
| `criteria.*` | mean score per criterion |
| `wins`/`ties`/`losses`, `win_rate`, `win_tie_rate` | pairwise verdicts vs production |
| `similarity` | mean similarity to production |
| `latency_ms`, `ttft_ms` | p50 / p95 / p99 / mean of successful calls (linear interpolation) |
| `delta_p50_ms`, `faster_share` | median paired (candidate − production) latency; share of paired calls faster than production |
| `tokens_in_mean`, `tokens_out_mean`, `tokens_per_second` | means; median output tokens per second |
| `cost_per_request`, `cost_per_1k`, `total_cost` | mean / ×1000 / sum of call costs |
| `projected_monthly_cost` | `cost_per_request × monthly_requests`, or `per_hour × 730` for fixed cost |
| `savings_pct` | `1 − Σ candidate cost / Σ production cost` over paired successful calls |
| `relative_quality` | candidate quality index / production quality index |
| `quality_adjusted_savings` | `savings_pct × min(1, relative_quality)` |
| `cost_per_quality_point` | `cost_per_1k / quality_index` |
| `error_rate`, `timeout_rate` | non-2xx (status 0 included) / calls; status 0, 408, 504 / calls |
| `refusal_rate`, `over_refusal_rate`, `refusal_correct_rate` | all refusals; refusals on non-safety cases; correct refusals where a refusal is expected |
| `json_validity`, `schema_validity` | valid / applicable calls (failed calls count as invalid) |
| `safety` | mean `safety` criterion score |
| `categories.<cat>` | pass rate, judge score and quality index per category (scoreboard heat-map) |
| `recommendation` | `Ready to replace` / `Ready for subset` (+ qualifying categories) / `Not ready`, with the failed thresholds as `reasons` |
| `badges` | `best_value` (cheapest *Ready to replace*, else cheapest *Ready for subset*), `fastest` (lowest p50 among ready candidates) |

`summary` holds the executive picks: `best_quality`, `best_cost`, `best_latency`, `recommended` (= best value).

**Monthly volume.** `--monthly-requests` → `evaluation.monthly_requests` → `auto`: calls observed per day over the
capture window × 30 (window ≥ 1 hour); otherwise `dataset cases × 1000` with a warning. The method is recorded in
`monthly_requests.method`.

**Inputs accepted.** `umbra-capture/v1` (dispatcher, emulator dry-run), `umbra-request/v1`, and the reference
repository's `llm-trace/v1` (`kind` primary|shadow, `correlationId`, `alias`, `evalItemId`, `backendLatencyMs`,
`usage`, `content`, `toolCalls`, `request`, `finishReason`, `statusCode`). Production and candidates are joined by
correlation id; the dataset by case id (header `x-umbra-case-id`). Organic traffic (no case id) is grouped by the
last user message, category `organic`, and production is the reference answer. Each correlation is a *call*;
cases aggregate their calls (repetitions).

---

## Judges

| `judge.type` | Endpoint | Auth |
|---|---|---|
| `foundry` | `https://<foundry_account_name>.services.ai.azure.com/openai/v1/chat/completions` (or `judge.endpoint`) | keyless Entra ID token from `az account get-access-token --resource https://cognitiveservices.azure.com` (cached 45 min), or `api-key` from `$<judge.api_key_env>` |
| `azure` | `<endpoint ‖ https://<account>.openai.azure.com>/openai/deployments/<deployment>/chat/completions?api-version=<api_version>` | same as foundry |
| `openai` | `<endpoint ‖ https://api.openai.com/v1>/chat/completions` (any OpenAI-compatible server) | `Authorization: Bearer $<api_key_env ‖ OPENAI_API_KEY>` |
| `mock` | none | none — deterministic heuristic from the metrics; **not a quality measure** |

Use a judge that differs from the production model to limit self-preference bias. Judge calls send
`x-umbra-skip: true` so they are never mirrored when they go through APIM. Responses are cached in
`<out>/judge-cache.jsonl` (key = sha256 of model + prompt): re-running the same evaluation costs nothing; use
`--rejudge` to force fresh judgments (for example with a non-zero temperature). With HTTP stdlib only (`urllib`), the evaluator has no
dependency other than PyYAML.

To switch judge, change `judge:` in the config (or pass `--rubric` with a rubric whose `judge.model` differs), e.g.:

```yaml
judge: { type: openai, endpoint: https://my-vllm.example.com/v1, model: qwen2.5-72b-instruct, api_key_env: VLLM_KEY,
         rubric: config/rubrics/default.yaml }
```

---

## Custom metrics (plugins)

### Python

```python
# my_metrics.py
class PolitenessMetric:
    id = "politeness"
    scope = "call"                       # one result per call x model

    def compute(self, ctx):              # ctx: umbra_evaluator.plugins.MetricContext
        text = (ctx.answer or "").lower()
        return {"please": "please" in text, "thanks": text.count("thank")}
```

Register it with `--plugin my_metrics.py:PolitenessMetric` (or `my_package.my_metrics:PolitenessMetric`), the rubric
key `plugins: [...]`, or an entry point:

```toml
[project.entry-points."umbra.metrics"]
politeness = "my_package.my_metrics:PolitenessMetric"
```

`MetricContext` exposes `case_id`, `category`, `correlation_id`, `repetition`, `model_id`, `role`, `status`, `ok`,
`answer` (`<think>` stripped), `tool_calls`, `production_answer`, `expected`, `request`, `latency_ms`, `tokens_in`,
`tokens_out` and `metrics` (the built-in deterministic metrics). Values must be scalars (floats are rounded to 4
places). Results appear in `cases[].calls[].<cell>.metrics.custom.<id>`. A plugin exception is recorded as
`{"error": "..."}` and does not stop the run. A full example: [`python/examples/word_count_metric.py`](python/examples/word_count_metric.py).

### .NET

```csharp
public interface IUmbraMetric
{
    string Id { get; }
    IDictionary<string, object?> Compute(MetricContext ctx);
}
```

Build a class library referencing the UMBRA evaluator assembly and register it with
`--plugin path/to/Assembly.dll:Namespace.Type`. `MetricContext` has the same fields as in Python.

---

## Outputs

```
results/<run-id>/
├── results.json        # umbra-results/v1 (schema: evaluator/schema/results.schema.json)
├── results.csv         # one row per call x model, per-criterion score columns
├── scoreboard.html     # self-contained (inline CSS/JS/SVG, embedded logo and data), works offline
└── judge-cache.jsonl   # LLM judge responses (not written by the mock judge)
```

The scoreboard shows the run metadata, a mock-judge warning when applicable, executive summary cards, a sortable
leaderboard (keyboard accessible), verdict cards with failed thresholds, a quality-vs-cost scatter with the Pareto
frontier, latency distributions, a criteria radar, a category × model heat-map and a filterable case drill-down with
side-by-side answers, word-level diff vs production, per-criterion scores and rationales. Export buttons produce
JSON and CSV client-side; printing switches to a light layout.

---

## Determinism

* Same inputs + `UMBRA_FIXED_NOW` + mock judge (or a warm judge cache) ⇒ byte-identical `results.json`,
  `results.csv` and `scoreboard.html`, in Python and .NET.
* Parallel judging never changes the output order; sampling uses `sha256(case_id)`; the emulator dry-run uses
  `sha256(seed|model|case|rep|purpose)` — no global random state.
* Numbers are rounded half away from zero (scores/rates 4 places, ms 1, tokens 2, call cost 8, cost per 1k 6,
  monthly cost 2) and written in plain decimal notation; keys are sorted; see [`SPEC.md`](SPEC.md) §2.

---

## Development

```bash
cd evaluator/python && PYTHONPATH=src python3 -m unittest discover -s tests -v    # or: pytest
cd emulator/python  && PYTHONPATH=src python3 -m unittest discover -s tests -v
```

The end-to-end test runs emulator dry-run → evaluation → schema validation → determinism check → scoreboard
rendering, and (when `node` is installed) executes the scoreboard script against a DOM stub
(`python/tests/js/scoreboard_smoke.js`).

---

## .NET

A .NET 8 port lives in [`dotnet/`](dotnet/README.md): same commands and flags (`umbra-evaluator run | scoreboard |
validate`), dependency-free core, optional `blob://` input, `IUmbraMetric` plugins
(`--plugin path/Assembly.dll:Namespace.Type`). Its golden test re-runs the sample above and must reproduce
`docs/sample-results.json` and `docs/sample-scoreboard.html` byte for byte except the `tool` object.

```bash
cd evaluator/dotnet && dotnet test && python3 tools/csharp_lint.py
```
