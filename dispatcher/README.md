# UMBRA Shadow Dispatcher

The Shadow Dispatcher reads mirrored production calls from Event Hubs and replays each one to every
enabled candidate model in `umbra.config.yaml`. It writes one `umbra-capture/v1` record for the
production call and one for each candidate call. The format is in
[`evaluator/schema/capture.schema.json`](../evaluator/schema/capture.schema.json).

```
client ──► APIM ──► production model ──► response to client (unchanged, never waits)
             │ outbound: umbra-capture-log (log-to-eventhub, async)
             ▼
        Event Hubs (umbra-request/v1, role=production)
             │
             ▼
   Shadow Dispatcher (Function App: Event Hub trigger | Container App Job: KEDA)
     ├─ normalise body (same rules as the APIM policy + per-candidate drop_params / overrides / floor)
     ├─ fan out (asyncio + httpx, per-candidate semaphore, timeout, retries)
     │     foundry ─ fireworks-foundry ─ baseten-foundry ─ custom-foundry ─ external
     ├─ OpenTelemetry span per call  ──► App Insights `dependencies` (umbra.candidate_call)
     └─ results store: blob | cosmos | table   (production + candidate umbra-capture/v1 records)
                                               ▼
                                     evaluators (python / dotnet)
```

## Shadow modes

`UMBRA_SHADOW_MODE` is set by Terraform. If it is unset, `apim.shadow.mode` from the config is used, and
the default is `eventhub`.

| Mode | Who calls the candidates | What the dispatcher does |
|---|---|---|
| `eventhub` (default) | The dispatcher | For each `role: production` record, it fans out to every enabled candidate and stores the production record and the candidate records together. Records with any other role are skipped. |
| `apim-fanout` | APIM (`send-one-way-request` to the `umbra-candidates` API) | It **does not fan out**. It persists every incoming record. Production records are converted to `umbra-capture/v1`. Candidate records keep their content, and their fields are normalised: `schema` and `role` are set, `request_id` is filled in (`uuid5(correlation_id + "/" + model_id)` when missing), `status` becomes an integer, the `latency` shape is fixed, non-object `usage` and `response` become `null`, `request` becomes `null`, `attempts` is set to 1 when missing, and a non-string `error` is stored as JSON text. Records with an unknown role are skipped. |

In `apim-fanout` mode the production record and the candidate records arrive as separate events. The blob
sink therefore writes one blob per record, `captures/<yyyy>/<mm>/<dd>/<correlation_id>.<model_id>.jsonl`,
so records never overwrite each other. The Cosmos and table sinks already store one item per record.
`python -m umbra_dispatcher replay` always fans out, whatever the mode is set to.

## Guarantees

* **Production is never affected.** APIM writes to Event Hubs with `log-to-eventhub`, which is
  asynchronous, so the client response never waits for the dispatcher. The dispatcher only reads Event
  Hubs. If it is slow, failing or stopped, the only effect is a growing backlog. Events older than
  `capture.retention_days` expire.
* **Candidate failures are recorded, not raised.** A failed call still produces a candidate record with
  `status` set to the HTTP status, or `0` for a timeout or transport error. The record also carries
  `error` (truncated to 4000 characters) and `attempts`.
* **Idempotent.** In `apim-fanout` mode, ids come from APIM, with the same uuid5 fallback when one
  is missing. A candidate record's `request_id` is `uuid5(correlation_id + "/" + candidate_id)`.
  The blob sink overwrites `captures/<yyyy>/<mm>/<dd>/<correlation_id>.jsonl`, and the cosmos and table
  sinks upsert. A redelivered event therefore replaces records instead of duplicating them. The `local`
  sink appends; it is meant for tests and replays.
* **Failed writes are retried.** Candidate call failures never raise; they become records. If decoding
  or persisting a batch fails, the Function logs the error and re-raises it. The `@app.retry`
  policy then retries the batch with exponential back-off, from 10 s up to 2 min, at most 3 times.
  This is safe because the record ids are deterministic and the sinks overwrite or upsert, so a retry
  replaces records instead of duplicating them. Note that in `eventhub` mode a retried batch calls the
  candidates again. The Container App Job stops without checkpointing and exits with code 1, so the
  next execution reads again from the last checkpoint.
* **Content is returned verbatim.** The dispatcher strips nothing, including `<think>…</think>`. The
  evaluators do that stripping.
* **Some records are skipped.** Records whose `role` is not `production` are skipped. So are records
  whose `request` is missing, is not a chat body, or has `request_truncated: true` (bodies longer than
  `apim.shadow.max_body_chars`). For a skipped request only the production record is stored.

## Layout

```
dispatcher/python/
  umbra_dispatcher/
    config.py      load YAML (UMBRA_CONFIG_B64 | path), defaults from dispatcher.default_*, validation
    providers.py   provider type -> (url, auth headers); Entra ID tokens; deterministic mock provider
    secrets.py     Key Vault (cached) with UMBRA_SECRET_<NAME> env override
    normalize.py   provider-neutral body + per-candidate transformations
    dispatch.py    async fan-out, retries, streaming/TTFT, CallResult
    store.py       blob | cosmos | table | local sinks
    telemetry.py   OpenTelemetry spans (azure-monitor-opentelemetry)
    handler.py     process_event / process_events -> umbra-capture/v1 records
    __main__.py    CLI (replay)
  function_app.py  Azure Functions v2 (Event Hub trigger, cardinality many)
  host.json        extension bundle v4, eventHubs batch settings
  job_main.py      Container App Job entrypoint (bounded drain + blob checkpoints)
  Dockerfile       python:3.11-slim, non-root (uid 10001), runs job_main.py
  requirements.txt / pyproject.toml / local.settings.json.example
  tests/           unittest (also runs under pytest)
```

## Environment variables

Terraform sets exactly these variables on the Function App and the Container App Job.

| Variable | Purpose |
|---|---|
| `UMBRA_CONFIG_B64` | Base64 of `umbra.config.yaml`. The value may also be JSON. If unset, `UMBRA_CONFIG_PATH` or `config/umbra.config.yaml` is used. |
| `EventHubConnection__fullyQualifiedNamespace` (`EventHubConnection__credential=managedidentity`, `EventHubConnection__clientId`) | Identity-based Event Hubs connection for the trigger. The job also accepts an `EventHubConnection` connection string. |
| `UMBRA_SHADOW_MODE` | `eventhub` or `apim-fanout`. Overrides `apim.shadow.mode`; see Shadow modes. |
| `UMBRA_EVENTHUB_NAME` | Event hub that receives the `umbra-request/v1` records. |
| `UMBRA_EVENTHUB_CONSUMER_GROUP` | Dedicated consumer group for the dispatcher. |
| `UMBRA_RESULTS_STORE` | `blob` (default), `cosmos`, `table` or `local`. |
| `UMBRA_RESULTS_ACCOUNT_URL`, `UMBRA_RESULTS_CONTAINER` | Blob sink: `https://<acct>.blob.core.windows.net` and the container (default `umbra-results`). The job also uses the account for checkpoints. |
| `UMBRA_COSMOS_ENDPOINT`, `UMBRA_COSMOS_DATABASE`, `UMBRA_COSMOS_CONTAINER` | Cosmos sink. The container's partition key must be `/correlation_id`. |
| `UMBRA_TABLE_ENDPOINT`, `UMBRA_TABLE_NAME` | Table sink. |
| `UMBRA_KEYVAULT_URL` | Key Vault that holds the provider API keys (`api_key_secret`, `auth.secret`). |
| `AZURE_CLIENT_ID` | User-assigned managed identity. If set, `ManagedIdentityCredential(client_id)` is used; otherwise `DefaultAzureCredential`. |
| `UMBRA_FOUNDRY_ENDPOINTS` | JSON map from candidate id or Foundry account name to the endpoint, for example `{"my-foundry":"https://my-foundry.openai.azure.com"}`. If an entry is missing, `https://<account>.openai.azure.com` is used. |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | Turns on OpenTelemetry export to Application Insights. |

Optional variables, for local runs and the job only:

| Variable | Purpose |
|---|---|
| `UMBRA_SECRET_<NAME>` | Local secret override. `fireworks-api-key` becomes `UMBRA_SECRET_FIREWORKS_API_KEY`. |
| `UMBRA_RESULTS_PATH` | File for the `local` sink. |
| `UMBRA_JOB_MAX_SECONDS` / `UMBRA_JOB_IDLE_SECONDS` / `UMBRA_JOB_BATCH_SIZE` | Job bounds. Defaults are 600, 30 and 32. |
| `UMBRA_CHECKPOINT_CONTAINER` / `UMBRA_CHECKPOINT_ACCOUNT_URL` | Where the job stores checkpoints. Defaults are `umbra-checkpoints` and the results account. |

### Required RBAC for the dispatcher identity

* Azure Event Hubs Data Receiver
* Storage Blob Data Contributor (results and checkpoints)
* Cosmos DB Built-in Data Contributor, or Storage Table Data Contributor, depending on the sink
* Key Vault Secrets User
* Cognitive Services OpenAI User on every Foundry account that is called with `auth: managed_identity`

## Providers

Every provider is called with the same OpenAI-compatible `POST …/chat/completions` contract.

| type | URL | Auth |
|---|---|---|
| `foundry`, `fireworks-foundry`, `baseten-foundry` | `https://<account>.openai.azure.com/openai/v1/chat/completions`, or the endpoint from `UMBRA_FOUNDRY_ENDPOINTS`. `<account>` is `foundry_account_name`, defaulting to `production.foundry_account_name`. `model` is set to `deployment_name`. | Default: Entra ID bearer token (scope `https://cognitiveservices.azure.com/.default`). With `auth: key`: `api-key: <secret api_key_secret, default <id>-api-key>`. |
| `custom-foundry` without `base_url` | Same as `foundry`: an existing (e.g. fine-tuned) deployment on the account | Same as `foundry` |
| `custom-foundry` with `base_url`, `external` | `base_url + /chat/completions` (Fireworks / Baseten APIs, Foundry managed compute, vLLM, TGI, …) | Default `Authorization: Bearer <secret api_key_secret, default <id>-api-key>` (what the OpenAI SDK sends; Baseten's OpenAI-compatible endpoints accept it too). `auth: {header, secret, prefix}` produces `<header>: <prefix><secret>` (prefix default `Bearer `). `auth: none` or `header: none` sends no credential. |
| `mock` | No network | Deterministic fake completion, for tests and demos |

### Adding a provider type

1. Add the type to `PROVIDER_TYPES` in `config.py`, and to `provider_type` in
   `evaluator/schema/capture.schema.json` and `config/umbra.schema.json`.
2. Add a branch to `build_provider()` in `providers.py` that returns
   `Provider(candidate.id, type, url, header_factory)`. The `header_factory` is an async callable that
   returns the auth headers; `_secret_header(name, secret, prefix)` covers most cases.
3. If the provider is not OpenAI-compatible, translate its response in `dispatch.parse_completion` or
   handle it in a dedicated branch. The resulting record shape must not change.
4. Add a URL and header test to `tests/test_config.py`.

## Request normalisation

These rules match `fragment-umbra-shadow-capture.xml`. Applying them again is harmless, and it also
covers bodies captured without the policy, such as local replays.

1. Drop `stream, stream_options, store, metadata, service_tier, prediction, modalities, audio,
   data_sources, user_security_context, reasoning_effort, verbosity, prompt_cache_key, safety_identifier,
   web_search_options, logit_bias`.
2. Rename `max_completion_tokens` to `max_tokens`. An existing `max_tokens` takes precedence.
3. Change the `developer` role to `system`.
4. Remove the candidate's `drop_params`.
5. Merge in the candidate's `request_overrides`.
6. Apply the `min_max_tokens` floor. It raises or sets `max_tokens`, and never lowers it.
7. Set `model` to the candidate model, or to the deployment name for Foundry.

## Retries, timeouts, concurrency, streaming

* **Attempts.** Each candidate gets `retries + 1` attempts. `timeout_seconds` bounds each attempt as a
  whole, including reading the full streamed body.
* **What is retried.** Status `0` (timeout or transport error), 408, 409, 425, 429 and 5xx. Other 4xx
  responses are returned immediately.
* **Back-off.** The dispatcher honours `retry-after-ms`, `x-ms-retry-after-ms` and `Retry-After`
  (seconds or an HTTP date), capped at 120 s. Without one of those headers it waits `2^(n-1)` seconds
  plus up to 50 % jitter, with the base capped at 60 s.
* **Latency.** `latency.total_ms` is measured on the final attempt. `attempts` records how many attempts
  were made.
* **Concurrency.** `max_concurrency` is enforced by an `asyncio.Semaphore` per candidate within one
  process. Across instances, the effective concurrency is that value multiplied by the number of
  instances (Functions scale-out or job parallelism).
* **Streaming.** With `dispatcher.stream: true`, the request is sent with
  `stream_options.include_usage=true`. `ttft_ms` is the time to the first chunk that carries
  content, `reasoning_content` or tool-call data. If no chunk carries any of these, the first chunk is
  used. Content, tool calls (merged by index), `finish_reason` and usage are reassembled.

## Telemetry

Each candidate call creates one span, `umbra.candidate_call`, with kind `CLIENT`. Its attributes are
`umbra.candidate_id`, `umbra.provider_type`, `umbra.status`, `umbra.latency_ms`, `umbra.correlation_id`,
`umbra.model` and `umbra.attempts`. The spans appear in App Insights `dependencies`:

```kusto
dependencies
| where name == "umbra.candidate_call"
| extend candidate = tostring(customDimensions["umbra.candidate_id"]), status = toint(customDimensions["umbra.status"])
| summarize calls = count(), errors = countif(status == 0 or status >= 400), p95 = percentile(todouble(customDimensions["umbra.latency_ms"]), 95) by candidate
```

## Local replay

You don't need Azure for a local replay. Run these commands from `dispatcher/python`:

```bash
# deterministic mock provider, no network, no credentials
python -m umbra_dispatcher replay --input captured.jsonl --config ../../config/umbra.config.yaml \
    --out results.jsonl --mock

# real providers; keys taken from the environment instead of Key Vault
export UMBRA_SECRET_FIREWORKS_API_KEY=... UMBRA_SECRET_BASETEN_API_KEY=...
python -m umbra_dispatcher replay --input captured.jsonl --config ../../config/umbra.config.yaml \
    --out results.jsonl --candidates fw-llama,bt-qwen [--stream] [--concurrency 16]
```

`--input` accepts `umbra-request/v1` or `umbra-capture/v1` production records, one JSON object per line.
Any other records are ignored. `--out` is overwritten unless you pass `--append`.

## Tests

```bash
cd dispatcher/python
python -m unittest discover -s tests -t . -v     # stdlib only
python -m pytest                                  # same tests, if pytest is installed
```

The HTTP tests (retries, Retry-After, timeout, streaming and the semaphore, using `httpx.MockTransport`)
are skipped when httpx is not installed. Everything else uses only the standard library. If PyYAML is
missing, a built-in parser for the documented YAML subset is used.

## Deploy

**Function App** (`dispatcher.hosting: function`, Flex Consumption):

```bash
cd dispatcher/python
func azure functionapp publish <function-app-name> --python
# or zip deploy (remote build)
zip -r ../dispatcher.zip . -x 'tests/*' '*__pycache__/*' '.pytest_cache/*' 'Dockerfile' '.dockerignore' \
  'job_main.py' 'local.settings.json*' 'pyproject.toml' '.funcignore'
az functionapp deployment source config-zip -g <rg> -n <function-app-name> --src ../dispatcher.zip --build-remote true
```

**Container App Job** (`dispatcher.hosting: containerapp_job`, KEDA Event Hub scaler):

```bash
cd dispatcher/python
docker build -t <registry>.azurecr.io/umbra-dispatcher:<tag> .
az acr login -n <registry> && docker push <registry>.azurecr.io/umbra-dispatcher:<tag>
# or build in ACR
az acr build -r <registry> -t umbra-dispatcher:<tag> .
az containerapp job update -g <rg> -n <job-name> --image <registry>.azurecr.io/umbra-dispatcher:<tag>
```

Each job execution drains Event Hubs and checkpoints after each processed batch. It exits after
`UMBRA_JOB_IDLE_SECONDS` with no events, or after `UMBRA_JOB_MAX_SECONDS` in total.
