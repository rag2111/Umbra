<p align="center">
  <img src="docs/assets/umbra-logo-small.png" alt="UMBRA" width="420">
</p>

<h3 align="center">Shadow-Test Open-Weight Models on Your Real AI Traffic</h3>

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

## Quick start

```bash
# 0. No Azure? See the whole pipeline in 1 minute (emulator -> evaluator -> scoreboard, all mocked)
./umbra.sh demo --dry-run

# 1. Check permissions, APIM, Foundry, quota and providers
./umbra.sh preflight

# 2. Deploy (existing or new APIM; existing APIM/Foundry are never modified beyond UMBRA objects)
./umbra.sh deploy

# 3. Send traffic (or point your app at the UMBRA API) and build the scoreboard
./umbra.sh smoke
./umbra.sh evaluate --lang python      # or --lang dotnet
```

PowerShell has the same commands and flags: `./umbra.ps1 preflight`, `./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod`.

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
