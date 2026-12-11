# UMBRA operator CLI

`./umbra.sh` (Bash 4+) and `./umbra.ps1` (PowerShell 7) are the operator command line of UMBRA. Both have the
same commands, the same flags, the same output layout (column headers, check names, JSON keys) and the same exit
codes. Every command is a standalone script that can also be run directly:

```text
umbra.sh   -> scripts/bash/<command>.sh   (shared library: scripts/bash/lib/common.sh)
umbra.ps1  -> scripts/pwsh/<command>.ps1  (shared module:  scripts/pwsh/lib/Common.psm1)
```

**Tools used:** only the Azure CLI (`az`, `az rest`, `az rest --skip-authorization-header` for non-Azure REST APIs such
as Fireworks, Baseten and self-hosted endpoints) and the native shell. Bash uses POSIX utilities (`awk`, `sed`,
`grep`, `date`, `base64`); `jq` is optional (a pure-Bash JSON value extractor is used when it is missing) and almost
never needed because every `az` call projects the data with `--query` (JMESPath) and `-o tsv`. PowerShell uses
`-o json` + `ConvertFrom-Json` with the same queries. No Python, no Node.
Exceptions, by design: `deploy` / `destroy` / `env` call **Terraform** (the infrastructure is Terraform), and
`smoke` / `evaluate` / `demo` launch the **emulator / evaluator executables** (Python or .NET); the scripts
themselves stay `az` + shell.

The configuration file `config/umbra.config.yaml` is parsed natively by both languages (YAML subset: block maps,
block lists `- key: v`, flow maps `{a: 1}`, flow lists `[a, b]`, single/double-quoted strings, comments; no anchors,
aliases or multi-line scalars). Keys are flattened identically in both parsers, e.g. `candidates.0.id`,
`production.pricing.input_per_1m`, `apim.shadow.include_operations.0`.

## Contents

- [Common flags, output and exit codes](#common-flags-output-and-exit-codes)
- [Commands](#commands) — [preflight](#preflight) · [check permissions](#check-permissions) · [check apim](#check-apim) ·
  [check foundry](#check-foundry) · [check quota](#check-quota) · [check provider](#check-provider) ·
  [provider register](#provider-register) · [provider models](#provider-models) · [candidates](#candidates) ·
  [deploy](#deploy) · [env](#env) · [smoke](#smoke) · [evaluate](#evaluate) · [demo](#demo) · [destroy](#destroy) ·
  [config validate](#config-validate) · [policy render](#policy-render) · version / help
- [Configuration keys used by the scripts](#configuration-keys-used-by-the-scripts)
- [Files written](#files-written)
- [Tests](#tests)

## Common flags, output and exit codes

| Bash | PowerShell | Meaning |
|---|---|---|
| `--config <file>` / `-c` | `-Config` | Configuration file. Default `config/umbra.config.yaml`, or env `UMBRA_CONFIG` |
| `--output table\|json` / `-o` | `-Output` | `table` (default, human) or `json` (one machine-readable document on stdout) |
| `--no-color` | `-NoColor` | Disable colours. `NO_COLOR` is honoured and colours are off when stdout is not a terminal |
| `--help` / `-h` | `-Help` | Command help |

PowerShell parameters are the PascalCase form of the Bash flags (`--resource-group` → `-ResourceGroup`,
`--plan-only` → `-PlanOnly`). `./umbra.ps1` also accepts the Bash spelling, so both of these work:

```powershell
./umbra.ps1 provider models -Provider baseten -Region northeurope
./umbra.ps1 provider models --provider baseten --region northeurope
```

`--flag=value` is accepted everywhere. Short aliases: `-n` name, `-g` / `--rg` resource group, `-l` region, `-o`
output, `-c` config, `-h` help.

**Result lines** (stdout): `STATUS  area  check  detail`, with `PASS` (green), `WARN` (yellow), `FAIL` (red), `INFO`
(cyan); tables follow each section; a `Summary:` line closes the command. Progress messages go to stderr.

**JSON output** (`--output json`, and the preflight report):

```json
{
  "command": "check foundry",
  "timestamp": "2026-12-11T21:36:27Z",
  "config": "/repo/config/umbra.config.yaml",
  "status": "PASS",
  "exit_code": 0,
  "summary": { "pass": 7, "warn": 0, "fail": 0, "info": 2 },
  "checks": [
    { "status": "PASS", "area": "foundry", "check": "exists", "detail": "my-foundry in rg-ai-prod (swedencentral), ..." }
  ],
  "tables": [
    { "title": "Deployments in my-foundry", "header": ["Deployment", "Model", "..."], "rows": [["gpt-4o-prod", "gpt-4o", "..."]] }
  ]
}
```

**Exit codes**

| Code | Meaning |
|---|---|
| `0` | OK — no FAIL (warnings allowed) |
| `1` | At least one FAIL (a blocking problem, a failed step, a refused confirmation) |
| `2` | Prerequisites missing (`az` not installed, not signed in, wrong subscription, config file missing or unparsable, `terraform` / runtime missing, no Terraform outputs) or invalid usage |

All commands are idempotent: re-running a check changes nothing; `provider register`, `deploy`, `env` and
`candidates add/remove` converge to the requested state (an existing candidate id makes `add` fail instead of
duplicating it).

## Commands

### preflight

Runs every readiness check and prints a verdict. Generalises the reference `check_readiness.py`: providers,
`Fireworks.EnableDeploy`, roles, catalog model checks (format / version / SKU / retirement / capacity ≤ max), quota
per usage pool vs summed requested capacity, EU Data Boundary warning, DataZone US/EU-only — for every provider.

```text
./umbra.sh preflight [--vault <name>] [--no-report]
./umbra.ps1 preflight [-Vault <name>] [-NoReport]
```

Order: `config validate` → `check permissions` → `check apim` → `check foundry` (production account, every Foundry
candidate account, judge account) → `check quota --brief` (`umbra.location` + the region of every Foundry account) →
`check provider` (each non-Foundry provider type in the config). Each check runs as an isolated child process.
Writes `reports/preflight-<yyyy-MM-dd-HHmmss>.json` with `{timestamp, config, subscription, verdict, checks:[{status,
area, check, detail}], tables:[{title, header, rows}]}` (plus `command`, `status`, `exit_code`, `summary`).

```text
== Summary ==

Preflight summary
Area         PASS  WARN  FAIL  INFO
-----------  ----  ----  ----  ----
config       1     1     0     0
prereq       1     0     0     0
permissions  16    0     0     2
apim         7     0     0     2
foundry      7     0     0     2
quota        0     0     0     2
provider     5     3     0     12

Summary: 37 PASS, 4 WARN, 0 FAIL, 20 INFO
Verdict: READY
Report:  /repo/reports/preflight-2026-12-11-213627.json
```

Exit: `0` READY, `1` NOT READY, `2` prerequisites missing.

### check permissions

```text
./umbra.sh check permissions [--assignee <object-id>]
```

Signed-in identity (`az account show`, `az ad signed-in-user show` or `az ad sp show`), subscription state, and RBAC
from `az role assignment list --assignee <oid> --scope <scope> --include-inherited --include-groups`:

| Scope | Required |
|---|---|
| UMBRA resource group (the subscription when `umbra.resource_group.create: true`) | Owner, or Contributor + User Access Administrator / Role Based Access Control Administrator (Terraform creates managed-identity role assignments) |
| same scope | Key Vault Secrets Officer (or Owner who can grant it) — WARN only |
| APIM resource group | `existing`: API Management Service Contributor (or Contributor / Owner); `new`: Contributor / Owner |
| each Foundry resource group | read access (Cognitive Services Contributor / Contributor when a candidate has `create: true`), rights to grant Cognitive Services User to the APIM / dispatcher identities, Cognitive Services OpenAI User / User for `candidates test` and the keyless judge (WARN) |

Resource providers (`az provider list`): Microsoft.ApiManagement, CognitiveServices, EventHub, KeyVault, Storage,
OperationalInsights, Insights, Microsoft.Web (dispatcher `function`) or Microsoft.App (`containerapp_job`),
Microsoft.DocumentDB when `capture.results_store: cosmos`. Not-registered required providers are FAIL with the
`az provider register -n ...` command to run.

### check apim

```text
./umbra.sh check apim [--name <apim>] [--rg <resource-group>]
./umbra.ps1 check apim [-Name <apim>] [-ResourceGroup <resource-group>]
```

Exists? (with `apim.mode: new` a missing service is INFO "will be created" and the name is checked with
`POST Microsoft.ApiManagement/checkNameAvailability`), SKU / capacity, region, platform version (stv1 = FAIL, stv2 /
mtv1 / v2 tiers OK), VNet mode (Internal = WARN), gateway URL, system-assigned identity (FAIL when missing),
existing APIs (`az apim api list`, FAIL if `apim.api_path` is taken by a non-UMBRA API), backends and loggers
(`az rest GET .../backends|loggers?api-version=2024-05-01`, Consumption-tier logger caveat) and the UMBRA objects that
already exist (APIs, backends, logger, named values, policy fragments) for idempotent re-deploys.

### check foundry

```text
./umbra.sh check foundry [--name <account>] [--rg <resource-group>]
./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod
```

Exists, region, kind (AIServices / OpenAI), endpoint, local auth disabled, public network access, and every
deployment (`az cognitiveservices account deployment list`: model name / version / format, SKU type, capacity shown as
TPM ×1000 or PTU, RAI policy). Verifies that the production deployment, the Foundry candidates (and Fireworks-on-Foundry
candidates) and the judge configured on this account exist; candidates with `create: true` are validated against the
region catalog instead (format, version, SKU, retirement, capacity ≤ max, EU Data Boundary, DataZone).

```text
== Foundry account my-foundry (rg-ai-prod) ==
PASS  foundry      exists                         my-foundry in rg-ai-prod (swedencentral), sku S0, provisioning state Succeeded
PASS  foundry      kind                           AIServices
INFO  foundry      endpoint                       https://my-foundry.cognitiveservices.azure.com/ (custom subdomain my-foundry)
PASS  foundry      local auth                     disabled - keyless access through managed identities (recommended)
PASS  foundry      public network                 publicNetworkAccess Enabled
INFO  foundry      deployments                    3 deployment(s) on my-foundry
PASS  foundry      deployment gpt-4o-prod         production: gpt-4o-prod -> gpt-4o 2024-11-20 (OpenAI) GlobalStandard 150 (150000 TPM)
PASS  foundry      deployment gpt-4.1-mini        candidate foundry-mini: gpt-4.1-mini -> gpt-4.1-mini 2025-04-14 (OpenAI) GlobalStandard 50 (50000 TPM)
PASS  foundry      deployment gpt-4.1             judge: gpt-4.1 -> gpt-4.1 2025-04-14 (OpenAI) GlobalStandard 100 (100000 TPM)

Deployments in my-foundry
Deployment    Model         Version     Format  SKU             Capacity          RAI policy           State
------------  ------------  ----------  ------  --------------  ----------------  -------------------  ---------
gpt-4o-prod   gpt-4o        2024-11-20  OpenAI  GlobalStandard  150 (150000 TPM)  Microsoft.DefaultV2  Succeeded
gpt-4.1-mini  gpt-4.1-mini  2025-04-14  OpenAI  GlobalStandard  50 (50000 TPM)    Microsoft.DefaultV2  Succeeded
gpt-4.1       gpt-4.1       2025-04-14  OpenAI  GlobalStandard  100 (100000 TPM)  Microsoft.DefaultV2  Succeeded

Summary: 7 PASS, 0 WARN, 0 FAIL, 2 INFO
```

### check quota

```text
./umbra.sh check quota [--region <region>] [--filter <text>] [--brief]
```

`az cognitiveservices usage list -l <region>` (usage name, current value, limit, unit) and
`az cognitiveservices model list -l <region>` (name, version, format, lifecycle, SKU capacity default/max, retirement).
For every Foundry-hosted candidate with `create: true` on an account in that region, the requested capacity is summed
per usage pool (the SKU's `usageName`, e.g. `OpenAI.GlobalStandard.gpt-4.1-mini`) and compared with
`limit - current` (FAIL with the quota-increase link when it does not fit). Deployments that already exist are not
counted twice. `--brief` (used by preflight) prints only the requested pools.

```text
PASS  quota        pool OpenAI.GlobalStandard.gpt-4.1-nano requested 150 <= free 200 (used 0 / limit 200) for nano
```

### check provider

```text
./umbra.sh check provider --provider fireworks|baseten|selfhosted [--vault <name>]
```

- **fireworks** — `az provider show -n Microsoft.CognitiveServices`, `az feature show --namespace
  Microsoft.CognitiveServices --name Fireworks.EnableDeploy` (FAIL when a candidate uses `hosting: foundry`, INFO
  otherwise) and a table of every feature containing "Fireworks".
- **all** — Marketplace terms (`az term show`) when a candidate has `marketplace: { publisher, offer, plan }`,
  otherwise `N/A (no Marketplace offer configured)`; the API key in Key Vault (secret `api_key_secret` / `auth.secret`,
  WARN when it still holds `REPLACE_ME`); endpoint reachability and authentication:
  `az rest --skip-authorization-header --method get --url <base_url>/models --headers @<600 file>` (key never on a
  command line, never printed). Defaults: Fireworks `https://api.fireworks.ai/inference/v1`, Baseten
  `https://inference.baseten.co/v1`.
- **Key Vault resolution**: `--vault`, env `UMBRA_KEYVAULT_NAME`, `.umbra/outputs.json` (`key_vault_name`), a vault
  tagged `umbra` / `project: umbra`. Without a vault the key is read from `FIREWORKS_API_KEY` / `BASETEN_API_KEY` /
  `SELFHOSTED_API_KEY`.

### provider register

```text
./umbra.sh provider register --provider fireworks
./umbra.sh provider register --provider fireworks|baseten|selfhosted [--wait] [--timeout-minutes 40] [--vault <name>] [--skip-key]
```

1. **fireworks**: registers Microsoft.CognitiveServices and the subscription feature `Fireworks.EnableDeploy`. With
   `--wait` the state is polled every 30 s (env `UMBRA_POLL_SECONDS`) for up to 40 minutes, then the provider is
   re-registered so the feature propagates (reference behaviour). Baseten / self-hosted: N/A.
2. `az term accept` for every candidate with a `marketplace` block (skipped when already accepted).
3. Reads the key from `FIREWORKS_API_KEY` / `BASETEN_API_KEY` / `SELFHOSTED_API_KEY` or prompts for it with hidden
   input (`read -s` / `Read-Host -AsSecureString`), then `az keyvault secret set --file <temp file>` (mode 600 under
   `.umbra/tmp`, deleted right after) for every secret name used by the provider's candidates. Unchanged secrets are
   left alone.

```text
== Register provider fireworks ==
PASS  provider     azure provider                 Microsoft.CognitiveServices already Registered
INFO  provider     feature Fireworks.EnableDeploy registration requested (state Registering)
WARN  provider     feature Fireworks.EnableDeploy state Registering - approval can take up to 40 minutes: rerun with --wait (the provider is re-registered afterwards)
INFO  provider     marketplace                    N/A (no Marketplace offer configured)
INFO  provider     key vault                      kv-umbra-dev (from .umbra/outputs.json)
INFO  provider     api key                        read from $FIREWORKS_API_KEY
PASS  provider     secret fireworks-api-key       stored in kv-umbra-dev (masked, 48 chars)
```

### provider models

```text
./umbra.sh provider models --provider baseten --region northeurope
./umbra.sh provider models --provider fireworks|baseten [--region <r>] [--account-id <id>] [--filter <text>] [--vault <name>]
```

- **Fireworks**: serverless models (`GET https://api.fireworks.ai/inference/v1/models`); with an account id
  (`--account-id`, `candidates[].account_id` or `FIREWORKS_ACCOUNT_ID`) also
  `GET https://api.fireworks.ai/v1/accounts/<id>/models` and `/deployments`; Fireworks on Foundry: the region catalog
  filtered on format `Fireworks` / name `FW-*` (version, SKUs, capacity default/max, retirement) and the matching quota
  lines.
- **Baseten**: Model APIs (`GET https://inference.baseten.co/v1/models`, `Authorization: Bearer`) and dedicated models
  (`GET https://api.baseten.co/v1/models`, `Authorization: Api-Key`).
- Region, rate limits and quota that a provider API does not expose are printed as
  `N/A (not exposed by provider)` — never invented.

```text
== Models from baseten ==
INFO  provider     api key                        from Key Vault kv-umbra-dev secret baseten-api-key
INFO  provider     region                         northeurope: N/A (not exposed by provider) - Baseten does not report serving regions through its API; models are listed regardless
INFO  provider     rate limits / quota            N/A (not exposed by provider)
PASS  provider     model apis                     3 model(s) from https://inference.baseten.co/v1/models
PASS  provider     dedicated models               2 model(s) from https://api.baseten.co/v1/models

Baseten Model APIs (inference.baseten.co)
Model                                          Owner    Region
---------------------------------------------  -------  ------
deepseek-ai/DeepSeek-V3-0324                   baseten  N/A
meta-llama/Llama-4-Maverick-17B-128E-Instruct  baseten  N/A
Qwen/Qwen3-235B-A22B                           baseten  N/A
```

### candidates

```text
./umbra.sh candidates list
./umbra.sh candidates add --id <id> --type foundry|fireworks|baseten|selfhosted [--model --base-url --deployment
       --account --account-rg --api-key-secret --input-price --output-price --per-hour --hosting direct|foundry
       --create --model-name --model-version --model-format --sku --capacity --disabled]
./umbra.sh candidates remove --id <id>
./umbra.sh candidates test --id <id> [--prompt "..."] [--max-tokens 64] [--vault <name>]
```

- `list` — ID, type, model / deployment, enabled, pricing.
- `add` — appends a candidate block at the end of the `candidates:` list by editing the text (every comment is kept;
  the indentation of the existing items is reused); fails when the id exists. Example:
  `./umbra.sh candidates add --id fw-qwen --type fireworks --model accounts/fireworks/models/qwen3-235b-a22b --input-price 0.22 --output-price 0.88`
- `remove` — removes the block and the comment lines attached to it; refuses to remove the last candidate.
  `add` followed by `remove` restores the file byte for byte.
- `test` — one chat completion. Foundry candidates: `az rest --method post --resource https://cognitiveservices.azure.com
  --url https://<account>.openai.azure.com/openai/v1/chat/completions` (Entra ID). Others:
  `az rest --skip-authorization-header` with the key from Key Vault / env. Prints HTTP status, latency (ms), prompt /
  completion tokens, cost estimate (token prices, or "fixed X/hour") and the first 200 characters of the answer.

```text
PASS  candidates   test foundry-mini              HTTP 200 in 412 ms, 12 prompt + 14 completion tokens, cost 0.000027 USD, finish_reason stop
```

### deploy

```text
./umbra.sh deploy [--plan-only] [--auto-approve] [--skip-preflight] [--dispatcher-package <zip>]
```

`preflight` (stops on NOT READY) → `terraform -chdir=infra/terraform init -input=false` →
`plan -input=false -detailed-exitcode -var config_path=<absolute config path> -var subscription_id=<active az subscription>
[-var dispatcher_package_path=<zip>] -out tfplan` (the root variables of `infra/terraform/variables.tf`) → confirmation (or
`--auto-approve`; required without a terminal) → `apply tfplan` → `terraform output -json > .umbra/outputs.json`
(mode 600) → `umbra env`. Terraform is the only non-`az` tool used.

### env

```text
./umbra.sh env [--outputs <file>] [--apim-subscription <name>] [--skip-key]
```

Writes `.umbra/env` (`export NAME='value'`) and `.umbra/env.ps1` (`$env:NAME = 'value'`), both mode 600, from the
Terraform outputs of `infra/terraform/outputs.tf` (reference `write-env.sh`):

| Terraform output | Variable |
|---|---|
| `apim_gateway_url` | `UMBRA_GATEWAY_URL` |
| `umbra_api_path` | `UMBRA_API_PATH` (fallback `apim.api_path`) |
| `umbra_api_base_url` | `UMBRA_ENDPOINT` (fallback gateway + path) |
| `resource_group_name` | `UMBRA_RESOURCE_GROUP` |
| `key_vault_name`, `key_vault_uri` | `UMBRA_KEYVAULT_NAME`, `UMBRA_KEYVAULT_URI` |
| `results_storage_account`, `results_container`, `results_store`, `cosmos_endpoint` | `UMBRA_RESULTS_ACCOUNT`, `UMBRA_RESULTS_CONTAINER` (fallback `captures`), `UMBRA_RESULTS_STORE`, `UMBRA_COSMOS_ENDPOINT` |
| `scoreboard_url`, `scoreboard_storage_account` | `UMBRA_SCOREBOARD_URL`, `UMBRA_SCOREBOARD_ACCOUNT` |
| `event_hub_namespace`, `event_hub_name` | `UMBRA_EVENTHUB_NAMESPACE`, `UMBRA_EVENTHUB_NAME` |
| `dispatcher_name`, `dispatcher_hosting` | `UMBRA_DISPATCHER_NAME`, `UMBRA_DISPATCHER_HOSTING` |
| `shadow_mode`, `application_insights_name` | `UMBRA_SHADOW_MODE`, `UMBRA_APPINSIGHTS_NAME` |

Plus `UMBRA_CONFIG`, `UMBRA_APIM_NAME` / `UMBRA_APIM_RESOURCE_GROUP` (from the config), `UMBRA_APIM_SUBSCRIPTION`
(`umbra-clients`, the APIM subscription created by `infra/terraform/modules/apim`; `--apim-subscription` overrides) and
`UMBRA_APIM_KEY`, read with `az rest --method post .../service/<apim>/subscriptions/umbra-clients/listSecrets` (the
same call as the `subscription_key_instructions` output) and masked in the output.

Load it with `source .umbra/env` (Bash) or `. ./.umbra/env.ps1` (PowerShell).

### smoke

```text
./umbra.sh smoke [--concurrency 4] [--repeat 1] [--limit <n>] [--lang python|dotnet] [--dataset <file.jsonl>]
```

Loads `.umbra/env` and runs the emulator against `$UMBRA_ENDPOINT` (`umbra_api_base_url`):
`PYTHONPATH=emulator/python/src python -m umbra_emulator run --config <cfg> --endpoint <url> --dataset <file>
--api-key-env UMBRA_APIM_KEY --concurrency <n> --repeat <n> [--limit <n>]`, or
`dotnet run --project emulator/dotnet/src/Umbra.Emulator -- run ...` when Python is not available (`--lang` forces
one). The APIM key (umbra-clients subscription) reaches the emulator through the environment variable named by
`--api-key-env`, never the command line.

### evaluate

```text
./umbra.sh evaluate [--lang python|dotnet] [--run-id <id>] [--input <file.jsonl|dir|blob>] [--pattern <glob>]
                    [--rubric <file>] [--mock-judge] [--publish] [--dry-run]
```

1. `--input blob` (default): `az storage blob download-batch --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
   --source $UMBRA_RESULTS_CONTAINER --destination .umbra/captures/<run-id>/` (container `captures` by default)
2. `python -m umbra_evaluator run --config <cfg> --input <captures> --out results/<run-id> --run-id <run-id>
   [--rubric] [--mock-judge] [--monthly-requests <evaluation.monthly_requests when numeric>]` (PYTHONPATH
   `evaluator/python/src`) or
   `dotnet run --project evaluator/dotnet/src/Umbra.Evaluator.Cli -- run ...`
3. `--publish`: `az storage blob upload --auth-mode login --account-name $UMBRA_SCOREBOARD_ACCOUNT
   --container-name '$web'` (`runs/<run-id>/index.html` and `index.html`) — the scoreboard static website
   (`scoreboard_storage_account`, served at `scoreboard_url`).

`--dry-run` prints the commands without running anything.

### demo

```text
./umbra.sh demo --dry-run [--lang python|dotnet] [--dataset <file>] [--run-id <id>] [--limit <n>]
./umbra.sh demo [--lang ...] [--concurrency 4] [--repeat 1]
```

`--dry-run` is the Azure-free pipeline test (reference `local-dry-run.sh`):
`PYTHONPATH=emulator/python/src python -m umbra_emulator dry-run --config <cfg> --dataset
datasets/contoso-customer-support/cases.jsonl --out .umbra/captures/<run-id>/captures.jsonl`, then
`PYTHONPATH=evaluator/python/src python -m umbra_evaluator run --input <that file> --dataset <dataset> --mock-judge
[--monthly-requests N]`, producing `results/<run-id>/results.json`, `results.csv` and `scoreboard.html` in a few
seconds. `--monthly-requests` is passed when `evaluation.monthly_requests` is a number (`auto` lets the evaluator
extrapolate). Without `--dry-run`: `smoke` then `evaluate` (reference `run-demo.sh`).

### destroy

```text
./umbra.sh destroy [--yes] [--purge]
```

Lists what will be destroyed (`terraform state list`, data sources excluded), asks you to type the environment name
(unless `--yes`), runs `terraform destroy -var config_path=...`, and with `--purge` purges the soft-deleted Key Vault
(and the APIM when `apim.mode: new`). Existing APIM / Foundry accounts / the production deployment are Terraform data
sources and are never destroyed. Stale `.umbra/outputs.json` and `.umbra/env*` are removed.

### config validate

```text
./umbra.sh config validate [--config <file>]
```

Native structural validation against the rules of `config/umbra.schema.json`: required sections and keys, candidate
fields per type (foundry → `deployment_name`; baseten / selfhosted → `base_url` + `model`; fireworks → `model`, or
`deployment_name` with `hosting: foundry`), enums, numeric ranges (`sampling_percent` 0–100, `max_body_chars`
1000–180000, ...), patterns (ids, environment, api_path, currency), unique candidate ids, unknown keys (typos), plus
warnings for placeholders (`<...>`, `REPLACE_ME`), unpriced models and a judge equal to production.

```text
== Configuration /repo/config/umbra.config.example.yaml ==
WARN  config       candidates[2].model            placeholder value '<baseten-model-id-or-slug>' - replace it before deploying
WARN  config       candidates[2].pricing          all prices are 0 - the model is reported as unpriced
PASS  config       schema                         configuration is valid: 4 candidate(s) (foundry, fireworks, baseten, selfhosted), apim.mode existing, shadow.mode eventhub

Summary: 1 PASS, 2 WARN, 0 FAIL, 0 INFO
```

### policy render

```text
./umbra.sh policy render [--mode eventhub|apim-fanout] [--out <dir>]
```

Renders `infra/terraform/policies/*.xml` (reference `render_policies.py`) into `.umbra/policies/<mode>/`:
`__PRODUCTION_BACKEND_ID__` → `umbra-production`; `__CANDIDATE_CALLS__` → a comment in `eventhub` mode, one
`send-one-way-request` per enabled candidate in `apim-fanout` mode (`umbra-candidate-call.xml` with `__CANDIDATE_ID__`,
`__PROVIDER_TYPE__`, `__MODEL__`, `__TIMEOUT__`, `__CANDIDATES_PATH__`, `__OVERRIDES_B64__` = base64 of
`request_overrides`, `__MIN_MAX_TOKENS__`); `__AUTH_CHOOSE__` → one `<when>` per candidate (managed identity for
Foundry, Key Vault-backed named value `{{umbra-cand-<id>-key}}` in the configured header otherwise). APIM named values
stay as `{{...}}` (Terraform creates them). Every output is checked: no placeholder left, well-formed XML once the C#
expressions `@(...)` / `@{...}` are blanked, a single policy inside `<backend>`. Paste the fragments into
APIM › Policy fragments and `existing-api-snippet.xml` into your LLM API policy.

### version / help

`./umbra.sh version`, `./umbra.sh help`, `./umbra.sh <command> --help`.

## Configuration keys used by the scripts

All keys come from `config/umbra.config.yaml` (see `config/umbra.config.example.yaml`). Two optional candidate keys
are read by the scripts in addition to the documented ones and are accepted by `config validate`:

- `marketplace: { publisher, offer, plan }` — Azure Marketplace offer whose terms `check provider` verifies and
  `provider register` accepts.
- `account_id` (Fireworks) — account used by `provider models` for `/v1/accounts/<id>/models|deployments`.

Environment variables: `UMBRA_CONFIG`, `UMBRA_KEYVAULT_NAME`, `FIREWORKS_API_KEY`, `BASETEN_API_KEY`,
`SELFHOSTED_API_KEY`, `FIREWORKS_ACCOUNT_ID`, `UMBRA_POLICY_DIR`, `UMBRA_POLL_SECONDS`, `NO_COLOR`; for tests
`UMBRA_STATE_DIR` (default `.umbra`), `UMBRA_REPORTS_DIR` (default `reports`) and `UMBRA_TODAY` (fixed date for the
retirement checks).

## Files written

| Path | Written by | Notes |
|---|---|---|
| `reports/preflight-<yyyy-MM-dd-HHmmss>.json` | preflight | JSON report |
| `.umbra/outputs.json` | deploy, env | `terraform output -json`, mode 600 |
| `.umbra/env`, `.umbra/env.ps1` | env | contain the APIM key, mode 600 |
| `.umbra/policies/<mode>/*.xml` | policy render | default output directory |
| `.umbra/captures/<run-id>/` | evaluate, demo | downloaded / simulated captures |
| `.umbra/tmp/` | every command | short-lived files (stderr capture, request bodies, headers / secret files), mode 600, deleted on exit — never `/tmp` |

## Tests

```bash
bash scripts/tests/run-bash-tests.sh        # offline tests (incl. the real Python dry-run demo when python3 exists): syntax, help, YAML parser, every command, exit codes
bash scripts/tests/check-parity.sh           # static Bash <-> PowerShell parity check
```

```powershell
Invoke-Pester -Path scripts/tests/Umbra.Tests.ps1 -Output Detailed   # Pester 5, mirrors the Bash suite
```

- **Fake Azure CLI**: `scripts/tests/fixtures/bin/az` (Bash) answers from `scripts/tests/fixtures/az-map.tsv` — a table
  `<glob over the arguments> | <fixture or =literal or !error> | <json shape>`. Fixtures hold the already-projected
  `--query` result as TSV; the stub converts them to JSON (`rows` / `list` / `scalar`) when the caller asks for
  `-o json` (PowerShell), so one fixture serves both languages. Scenarios (`AZ_STUB_SCENARIO=noperm|loggedout`) override
  entries; `AZ_STUB_LOG` records every call (used to prove secrets never appear on a command line).
- The Bash runner puts the stub first on `PATH`; on filesystems that forbid executing files (noexec mounts) it falls
  back to an exported `az` Bash function. On Linux / macOS, `pwsh` finds the same Bash stub on `PATH` as `az`; on
  Windows the Pester suite uses `fixtures/bin/windows/az.cmd` → `az.ps1` (PowerShell port of the stub).
- The Pester suite also runs the Bash CLI (when `bash` is available) and asserts that both produce the same output.
- `check-parity.sh` verifies that every `scripts/bash/*.sh` has a `scripts/pwsh/*.ps1` twin, every long flag of a Bash
  usage text has a PascalCase parameter (or alias) in the `.ps1`, and every literal table header and check name of the
  Bash script exists in its PowerShell twin.
- Scratch output goes to `scripts/tests/.out` / `.out-pester` and is deleted after a successful run
  (`KEEP_TEST_OUTPUT=1` keeps it).
- The repository `.gitignore` ignores every `bin/` directory: keep `scripts/tests/fixtures/bin/` under version control
  (`git add -f scripts/tests/fixtures/bin` or a `!scripts/tests/fixtures/bin/` rule).
