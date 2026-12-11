# UMBRA emulator (Python)

Stdlib-only traffic emulator. Three commands:

```bash
cd emulator/python
# 1. replay a dataset through APIM (the customer's app, emulated)
UMBRA_API_KEY=<apim-subscription-key> PYTHONPATH=src python -m umbra_emulator run \
    --config ../../config/umbra.config.yaml --dataset ../../datasets/contoso-customer-support/cases.jsonl \
    --endpoint https://apim-contoso.azure-api.net/umbra/openai --concurrency 4 --repeat 2 --jitter-ms 0-800 --ui

# 2. fully offline: simulate production and every enabled candidate (no Azure, deterministic)
PYTHONPATH=src python -m umbra_emulator dry-run --config ../../config/umbra.config.yaml \
    --dataset ../../datasets/contoso-customer-support/cases.jsonl --out ../../captures/dry-run/captures.jsonl --seed 42 --repeat 2

# 3. bring your own data
PYTHONPATH=src python -m umbra_emulator convert my-prompts.csv my-dataset.jsonl
```

## `run`

| Flag | Default | Meaning |
|---|---|---|
| `--config` | `config/umbra.config.yaml` | production deployment name and API version |
| `--dataset` | contoso dataset | UMBRA dataset JSONL |
| `--endpoint` | – | APIM base URL **including the API path** (`.../umbra/openai`); `/deployments/<production.deployment_name>/chat/completions?api-version=...` is appended (a URL already containing `/chat/completions` is used as is) |
| `--api-key-env` | `UMBRA_API_KEY` | env var with the APIM subscription key, sent as `api-key` |
| `--direct` | off | call production directly (`https://<foundry_account_name>.openai.azure.com/...`) with a keyless `az` token — no shadowing, useful for a baseline |
| `--concurrency` | 4 | parallel requests |
| `--rate` | unlimited | max requests per second (global) |
| `--repeat` | 1 | repetitions of the whole dataset |
| `--jitter-ms` | 0 | random delay before each request: `max` or `min-max` |
| `--limit` | all | first N cases |
| `--token-limit-param` | `max_tokens` | `max_completion_tokens` for reasoning models / newer API versions |
| `--api-version` | `production.api_version` | Azure OpenAI data-plane version |
| `--timeout` | 120 | seconds per request |
| `--out` | `results/emulator` | directory of the run log (`emu-<timestamp>.jsonl`, one line per request) |
| `--ui`, `--port` | off, 8765 | branded live progress page on `http://127.0.0.1:<port>/` (polls `/status`) |

Every request carries `x-umbra-case-id`, `x-umbra-correlation-id` (new UUID), `x-eval-item-id` (reference
compatibility) and `x-client-app: umbra-emulator`.

## `dry-run`

Writes `umbra-capture/v1` records for production and every enabled candidate from each model's
`dry_run: {quality, latency_ms, tokens_per_second, error_rate}` profile: good answers are the dataset's expected
answers, degraded answers are realistic failure modes (dropped facts, altered numbers, JSON wrapped in prose,
wrong labels, wrong tool arguments, compliance instead of refusal, truncation, wrong language). Timestamps span 24 h
from 2026-12-01T00:00:00Z. The algorithm is normative ([`evaluator/SPEC.md`](../../evaluator/SPEC.md) §14) so the
.NET emulator produces the same bytes. `--ui` keeps the progress page open after the run.

## `convert`

CSV with columns `prompt[,expected][,category][,system]` (header optional) or OpenAI chat-log JSONL
(`{"messages": [...]}`; a trailing assistant message becomes the expected answer) → UMBRA dataset JSONL.

## Tests

```bash
PYTHONPATH=src python3 -m unittest discover -s tests -v
```
