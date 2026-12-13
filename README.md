<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/umbra-logo-small-light.png">
    <img src="docs/assets/umbra-logo-small.png" alt="UMBRA" width="420">
  </picture>
</p>

<h3 align="center">Shadow-Test Any Models on Your Real AI Traffic</h3>

<p align="center">
  <a href="../../actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/badge/CI-GitHub_Actions-4B48FC?style=flat-square"></a>
  <a href="LICENSE"><img alt="MIT" src="https://img.shields.io/badge/license-MIT-972EFB?style=flat-square"></a>
  <img alt="Terraform" src="https://img.shields.io/badge/Terraform-azurerm_4_%2B_azapi_2-6A5DFB?style=flat-square">
  <img alt="Python" src="https://img.shields.io/badge/Python-3.11+-1AE9FC?style=flat-square">
  <img alt=".NET" src="https://img.shields.io/badge/.NET-8-4B48FC?style=flat-square">
  <img alt="Scripts" src="https://img.shields.io/badge/scripts-Bash_%7C_PowerShell-51598D?style=flat-square">
</p>

UMBRA mirrors ("shadows") the production AI traffic that already flows through **Azure API Management**
to your **production model** (an Azure AI Foundry deployment) and asynchronously replays every sampled
request against any number of **candidate models** — lighter Foundry deployments, **Fireworks AI**,
**Baseten** or any **self-hosted OpenAI-compatible** endpoint (vLLM, TGI, Ollama, AKS, Container Apps…).

Your users only ever receive the production answer: shadowing is fire-and-forget and never adds latency.
Captured request/response pairs are scored by an **LLM judge** plus deterministic metrics and rendered into
a branded, self-contained **scoreboard**: quality, win/tie/loss vs production, latency (p50/p95/p99, TTFT),
cost per 1k requests, projected monthly cost, savings and a clear recommendation per model.

📖 **Documentation:** GitHub Pages site in [`docs/`](docs/index.html) · 🧭 [Architecture](docs/architecture.html) ·
📊 [Sample scoreboard](docs/sample-scoreboard.html)

### ▶ Watch the 2-minute overview

<a href="video/out/umbra-explainer.mp4"><img src="video/out/poster.png" alt="UMBRA explainer video — watch the 2-minute overview" width="720"></a>

[Watch the 2-minute overview (MP4)](video/out/umbra-explainer.mp4) · [Captions (SRT)](video/out/umbra-explainer.srt)

## Quick start

```bash
# 0. No Azure? See the whole pipeline in 1 minute (emulator -> evaluator -> scoreboard, all mocked)
./umbra.sh demo --dry-run

# 1. Official Azure prices of the Foundry models into the config, then check permissions, APIM, Foundry,
#    quota and providers
./umbra.sh pricing update
./umbra.sh preflight

# 2. Deploy (existing or new APIM; existing APIM/Foundry are never modified beyond UMBRA objects;
#    missing Foundry resource groups / accounts / projects / deployments are created as configured)
./umbra.sh deploy

# 3. Publish the Shadow Dispatcher code (deploy only creates the empty Function App; see below)
source .umbra/env
(cd dispatcher/python && func azure functionapp publish "$UMBRA_DISPATCHER_NAME" --python)

# 4. Send traffic (or point your app at the UMBRA API) and build the scoreboard
./umbra.sh smoke
./umbra.sh evaluate --lang python      # or --lang dotnet
```

PowerShell has the same commands and flags: `./umbra.ps1 preflight`, `./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod`.

### Publishing the Shadow Dispatcher

With `dispatcher.hosting: function` (default), `./umbra.sh deploy` creates the Flex Consumption Function App but
does **not** upload its code unless you pass `--dispatcher-package <zip>`. Without the code nothing reads the Event
Hub, so `./umbra.sh evaluate` fails with `no capture found`. Publish it after the first deploy and every time
`dispatcher/python` changes (`.umbra/env` is written by `deploy`):

```bash
source .umbra/env    # UMBRA_DISPATCHER_NAME, UMBRA_RESOURCE_GROUP

# Option A - Azure Functions Core Tools
cd dispatcher/python && func azure functionapp publish "$UMBRA_DISPATCHER_NAME" --python

# Option B - Azure CLI only (zip deploy with remote build)
cd dispatcher/python
zip -r ../dispatcher.zip . -x 'tests/*' '*__pycache__/*' '.pytest_cache/*' 'Dockerfile' '.dockerignore' \
  'job_main.py' 'local.settings.json*' 'pyproject.toml' '.funcignore'
az functionapp deployment source config-zip -g "$UMBRA_RESOURCE_GROUP" -n "$UMBRA_DISPATCHER_NAME" \
  --src ../dispatcher.zip --build-remote true
```

Check that the trigger is registered: `az functionapp function list -g "$UMBRA_RESOURCE_GROUP" -n
"$UMBRA_DISPATCHER_NAME" -o table` must list `umbra_shadow_dispatcher` (`eventHubTrigger`). Option B may print
`Failed to fetch host key` at the end; that is expected with identity-only storage. Events sent before the code was
published are not replayed, so run `./umbra.sh smoke` again afterwards. With `dispatcher.hosting:
containerapp_job` there is no publish step: build and push the image from `dispatcher/python/Dockerfile` (see
[`dispatcher/README.md`](dispatcher/README.md)).

## How it works

```
Client app ──► APIM (UMBRA API) ──► Production Foundry deployment ──► response to client
                    │
                    └─(async, fire-and-forget, sampled)──► Event Hub "umbra-requests"
                                                                 │
                                         Shadow Dispatcher (Azure Function / Container App Job)
                                                                 │ fan-out in parallel
                         ┌──────────────┬──────────────┬─────────┴────┬───────────────┐
                    Foundry cand.   Fireworks      Baseten       Self-hosted   (N more)
                                                                 │
                                      Results store (Blob / Cosmos DB / Table) + App Insights
                                                                 │
                                         Evaluator (Python | .NET) + LLM Judge (Foundry)
                                                                 │
                                         Scoreboard (static HTML) → Storage static website
```

An alternative `apim-fanout` mode keeps the reference design (one `send-one-way-request` per candidate
straight from APIM). See [`docs/decisions.md`](docs/decisions.md) for why both exist.

## Repository layout

| Path | Content |
|---|---|
| [`config/`](config) | `umbra.config.yaml` (single source of configuration), commented example, JSON schema, rubrics |
| [`infra/terraform/`](infra/terraform) | Modules `core`, `apim`, `production_backend`, `candidates`, `capture`, `dispatcher`, `scoreboard_hosting`, `rbac`, `observability`; APIM policies |
| [`scripts/`](scripts) | Bash and PowerShell commands behind `umbra.sh` / `umbra.ps1` (Azure CLI + native shell only) |
| [`dispatcher/`](dispatcher) | Shadow fan-out service (Python, Azure Functions or Container App Job) |
| [`evaluator/`](evaluator) | Python and .NET evaluators (same `results.json` schema and scoreboard), [spec](evaluator/SPEC.md), [docs](evaluator/README.md) |
| [`emulator/`](emulator) | Python and .NET traffic emulators with `--dry-run` (zero Azure) and a live web UI |
| [`datasets/`](datasets) | Synthetic Contoso customer-support dataset (67 cases, 12 categories) |
| [`scoreboard/template/`](scoreboard/template) | Shared self-contained scoreboard template |
| [`docs/`](docs) | GitHub Pages site, reference analysis, decision log, sample scoreboard |

## Credits

UMBRA generalises [`rag2111/fireworks-shadow-eval`](https://github.com/rag2111/fireworks-shadow-eval) — every
capability of that repository is preserved; see [`docs/reference-analysis.md`](docs/reference-analysis.md).

## Data governance

Shadow traffic sends your users' prompts to every candidate provider. Get approval from your data owner,
enable `apim.shadow.redact_pii`, or use the synthetic dataset. See [security](docs/security.html).

## License

[MIT](LICENSE)
