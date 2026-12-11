# UMBRA – Terraform deployment

Deploys everything UMBRA needs to shadow-test open-weight models on your real AI traffic, driven by the **one**
configuration file `config/umbra.config.yaml` (Terraform reads it with `yamldecode`; there are no other settings).

```
Client ──► APIM "UMBRA API" ──► existing production Foundry deployment ──► client      (answer path unchanged)
              │ inbound : umbra-shadow-capture  (sampling, provider-neutral copy of the body)
              │ outbound: umbra-capture-log     (log-to-eventhub, asynchronous, never delays the response)
              ▼
        Event Hub "umbra-requests" ──► Shadow Dispatcher ──► candidates ──► results store (Blob | Cosmos DB | Table)

apim.shadow.mode = apim-fanout: APIM itself sends one send-one-way-request per candidate to the internal
"umbra-candidates" API (path <api_path>-candidates, backends umbra-cand-<id>), which logs the answers to Event Hubs.
```

## Commands

```bash
az login
terraform -chdir=infra/terraform init
terraform -chdir=infra/terraform plan -var "config_path=$(pwd)/config/umbra.config.yaml" -out tfplan
terraform -chdir=infra/terraform apply tfplan
terraform -chdir=infra/terraform output
```

`./umbra.sh deploy` / `./umbra.ps1 deploy` run the same commands after the preflight checks.

Variables (see `terraform.tfvars.example`): `config_path` (default `../../config/umbra.config.yaml`, relative to
`infra/terraform`), `subscription_id` (default `null` → `umbra.subscription_id` from the config, else
`ARM_SUBSCRIPTION_ID` / the `az` default), `dispatcher_package_path` (default `null`), `key_vault_purge_protection_enabled`
(default `false`).

State is local by default. For a remote state copy `backend.tf.example` to `backend.tf` (azurerm backend, Entra ID
auth) and run `init -migrate-state`.

### After the first apply

1. **Provider keys** – Key Vault secrets are created as `REPLACE_ME` placeholders (`ignore_changes = [value]`, so
   Terraform never stores or overwrites real keys). Fill them in:
   `az keyvault secret set --vault-name "$(terraform -chdir=infra/terraform output -raw key_vault_name)" --name fireworks-api-key --value <key>`
   (output `key_vault_secret_placeholders` lists the names; `./umbra.sh provider register` does it interactively).
2. **Dispatcher code** – with `dispatcher_package_path = null` Terraform deploys the infrastructure only; run the command
   in output `dispatcher_publish_command` (`cd dispatcher/python && func azure functionapp publish <app> --python`).
   For `containerapp_job` the job runs `dispatcher.image` (default `ghcr.io/umbra-ai/umbra-dispatcher:latest`).
3. **Client key** – run the command in output `subscription_key_instructions`
   (`az rest --method post --url "https://management.azure.com<subscription id>/listSecrets?api-version=2022-08-01" --query primaryKey -o tsv`)
   and point your client at `umbra_api_base_url` with header `api-key: <key>`. No key is ever a Terraform output.

## Modules

| Module | Creates |
|---|---|
| `core` | Resource group (or lookup when `umbra.resource_group.create: false`), Log Analytics (retention `max(30, capture.retention_days)`), workspace-based Application Insights, Key Vault (RBAC, soft delete 7 days, purge protection off by default), results storage account (containers `captures`, `results`; lifecycle delete after `retention_days`; TLS 1.2; no public blob access; shared keys disabled) |
| `apim` | `mode: new` → API Management (`<sku>_<sku_capacity>`, `Consumption_0`, system-assigned identity) + diagnostic setting to Log Analytics. `mode: existing` → **data lookup only**. In both modes only UMBRA objects: named values `umbra-*`, policy fragments `umbra-shadow-capture` / `umbra-capture-log` / `umbra-capture-error` (rawxml), logger `umbra-capture-logger` (Event Hubs, managed identity), API `umbra-api` (4 operations), product `umbra`, subscription `umbra-clients`; for `apim-fanout` also API `umbra-candidates`, subscription `umbra-shadow` and Key Vault backed named values `umbra-cand-<id>-key` |
| `production_backend` | Looks up the existing production Foundry account and creates the APIM backend `umbra-production` (`<endpoint>openai`); `production.type: external` → `base_url` + Key Vault backed named value `umbra-production-key` |
| `candidates` | Per enabled candidate: APIM backend `umbra-cand-<id>` (Foundry → `https://<account>.openai.azure.com/openai/v1`, others → `base_url`), Key Vault secret placeholders, optional `azurerm_cognitive_deployment` for `create: true` (Foundry, or Fireworks with `hosting: foundry`, format `Fireworks`) |
| `capture` | Event Hubs namespace (local auth disabled), hub `umbra-requests` (retention `min(retention_days, 7)`), consumer groups `dispatcher` and `evaluator`, optional Event Hubs Capture (Avro), Cosmos DB serverless (`results_store: cosmos`) or table `umbracaptures` (`results_store: table`) |
| `dispatcher` | User-assigned identity; `function` → Flex Consumption plan + Python 3.11 function app (identity-based host and deployment storage); `containerapp_job` → Container Apps environment + event-driven job (KEDA `azure-eventhub` scaler authenticated with the identity) |
| `scoreboard_hosting` | Separate storage account with a static website (`index.html` placeholder until the first `umbra scoreboard publish`) |
| `rbac` | All role assignments (below) |
| `observability` | Workbook **UMBRA – Shadow traffic** (calls by candidate, latency p50/p95, errors by status, sampled volume) over the dispatcher `dependencies` telemetry (`customDimensions["umbra.candidate_id"]`, `umbra.status`, `umbra.latency_ms`, `umbra.correlation_id`) |

The APIM policy templates in `policies/` are consumed verbatim; Terraform only renders their `__PLACEHOLDERS__`.

## Existing vs new APIM

| | `apim.mode: existing` (default) | `apim.mode: new` |
|---|---|---|
| APIM service | `data "azurerm_api_management"` – read only | `azurerm_api_management` created in `apim.resource_group` |
| Identity | Must already have a **system-assigned** identity; a postcondition stops the plan with instructions otherwise | Created with a system-assigned identity |
| Diagnostics | Untouched | Diagnostic setting to the UMBRA Log Analytics workspace |
| UMBRA objects | Added (names prefixed `umbra`) | Added |
| `terraform destroy` | Removes only the UMBRA objects | Removes the service too |

To shadow an **existing** LLM API instead of moving clients to the UMBRA API, add the fragments to that API's policy
yourself: `policies/existing-api-snippet.xml` (Terraform never edits APIs it did not create).

## What UMBRA never modifies

* The existing APIM service: SKU, identity, networking, diagnostics, other APIs, products, subscriptions, policies.
  No role is ever assigned **on** the APIM service.
* Foundry / Azure OpenAI accounts and the production deployment: looked up with data sources only. UMBRA creates a
  deployment *inside* an account only for a candidate with `create: true`, and role assignments ("Cognitive Services
  OpenAI User") on referenced accounts.
* Resource groups it did not create (`umbra.resource_group.create: false`).
* Secret values (placeholders only, `ignore_changes`).

Output `created_by_umbra` lists every resource id this deployment owns.

## Permissions

The identity running Terraform needs **Owner** (or **Contributor + User Access Administrator / Role Based Access
Control Administrator**) on the UMBRA resource group, the APIM resource group (to create child objects; for an existing
APIM the API Management Service Contributor role on the service is enough for the UMBRA objects) and on the Foundry
account(s) (deployments for `create: true`, role assignments). The provider uses Entra ID for storage data-plane calls
(`storage_use_azuread = true`) because shared keys are disabled.

Role assignments made by the `rbac` module:

| Principal | Role | Scope |
|---|---|---|
| APIM system identity | Cognitive Services OpenAI User | production account + Foundry candidate accounts |
| APIM system identity | Key Vault Secrets User | UMBRA Key Vault |
| APIM system identity | Azure Event Hubs Data Sender | hub `umbra-requests` |
| Dispatcher identity | Azure Event Hubs Data Receiver | hub |
| Dispatcher identity | Cognitive Services OpenAI User | Foundry candidate accounts + judge account |
| Dispatcher identity | Key Vault Secrets User | Key Vault |
| Dispatcher identity | Storage Blob Data Contributor (+ Storage Table Data Contributor for `table`, Cosmos DB Built-in Data Contributor for `cosmos`) | results store |
| Dispatcher identity | Storage Blob Data Owner (in the `dispatcher` module, before the app exists) | function host storage |
| Deployer | Key Vault Secrets Officer | Key Vault |
| Deployer | Storage Blob Data Contributor | results + scoreboard accounts (+ Table / Cosmos data roles when used) |
| Deployer | Azure Event Hubs Data Receiver | hub (live collection by the evaluator) |
| Deployer | Cognitive Services OpenAI User | judge account |

Role assignments take a few minutes to propagate. If the first apply fails with 403 on a Key Vault secret, a Key Vault
backed named value or the scoreboard blob, simply run `apply` again.

## Design decisions

* **`capture.sink: appinsights` still deploys Event Hubs** (docs/decisions.md D12): App Insights samples and truncates
  bodies and is not an at-least-once queue for the dispatcher. `capture.sink: storage` additionally enables Event Hubs
  Capture (Avro) into container `eventhub-capture` of the results account. Capture writes with the service's own access,
  so in that mode **shared-key access is enabled on the results account** (it stays disabled otherwise).
* **Flex Consumption storage**: the function uses identity-based deployment storage
  (`storage_authentication_type = UserAssignedIdentity`) and `AzureWebJobsStorage__*` identity settings, so its storage
  account keeps shared keys disabled. If an organisation policy forces connection-string storage for Functions, set
  `shared_access_key_enabled = true` on `azurerm_storage_account.function` and switch to `StorageAccountConnectionString`.
* **Keyless everywhere**: Event Hubs namespace and Cosmos DB have local auth disabled; APIM logs with its system
  identity (`eventhub { endpoint_uri = "<ns>.servicebus.windows.net" }` without a client id); the dispatcher uses one
  user-assigned identity (`AZURE_CLIENT_ID`).
* **Container App Job scaling**: `azurerm_container_app_job` in the 4.x range has no `identity` on KEDA scale rules, so
  `azapi_update_resource` sets it through ARM (`Microsoft.App/jobs@2025-01-01`) and is re-applied whenever azurerm
  updates the job (`replace_triggered_by`). Checkpoints live in container `umbra-checkpoints` of the results account.
* **apim-fanout**: the dispatcher is still deployed (it persists the Event Hubs records) and receives
  `UMBRA_SHADOW_MODE=apim-fanout`, so it can skip its own fan-out: in that mode APIM already calls the candidates.
* **Production external**: the UMBRA API policy's managed-identity block is replaced by
  `Authorization: Bearer {{umbra-production-key}}` (Key Vault backed).
* **OpenAI v1 route** (`POST <api_path>/chat/completions`, model in the body) is rewritten to `/openai/v1/chat/completions`
  for a Foundry production account by an operation-level policy.

## Dispatcher settings (exact names)

`UMBRA_CONFIG_B64`, `EventHubConnection__fullyQualifiedNamespace`, `EventHubConnection__credential=managedidentity`,
`EventHubConnection__clientId`, `UMBRA_EVENTHUB_NAME`, `UMBRA_EVENTHUB_CONSUMER_GROUP=dispatcher`, `UMBRA_RESULTS_STORE`,
`UMBRA_RESULTS_ACCOUNT_URL`, `UMBRA_RESULTS_CONTAINER=captures`, `UMBRA_COSMOS_ENDPOINT` / `UMBRA_COSMOS_DATABASE=umbra` /
`UMBRA_COSMOS_CONTAINER=captures` (cosmos), `UMBRA_TABLE_ENDPOINT` / `UMBRA_TABLE_NAME=umbracaptures` (table),
`UMBRA_KEYVAULT_URL`, `AZURE_CLIENT_ID`, `UMBRA_FOUNDRY_ENDPOINTS` (JSON account → endpoint for production, candidates and
judge), `UMBRA_SHADOW_MODE`, `APPLICATIONINSIGHTS_CONNECTION_STRING` (function: written by the provider from
`site_config`; job: Container Apps secret). The job also gets `UMBRA_CHECKPOINT_ACCOUNT_URL` / `UMBRA_CHECKPOINT_CONTAINER`.

A zip passed as `dispatcher_package_path` must contain the dependencies (`pip install -r requirements.txt -t
.python_packages/lib/site-packages`): Flex Consumption does not build packages deployed this way.

## Naming

`<prefix>-<env>-<type>-<suffix>` with a random 5-character suffix (`umbra-dev-evhns-k3x9q`); storage accounts are
lowercase without dashes (`umbradevstk3x9q`, `…sb…` scoreboard, `…fn…` function host) and Key Vault names stay within
24 characters.

## Offline checks

`terraform` is not needed for these:

```bash
python3 infra/terraform/tests/static_check.py   # HCL lexing, references, module calls, configs, policy rendering, fmt rules
python3 -m unittest tests/policies/test_policies.py
```

`tests/umbra.config.new.yaml` is a second configuration (new BasicV2 APIM, `apim-fanout`, a Foundry candidate with
`create: true`, `containerapp_job`, Cosmos DB) used by the static check and for greenfield plans:
`terraform -chdir=infra/terraform plan -var "config_path=$(pwd)/infra/terraform/tests/umbra.config.new.yaml"`.
In CI run `terraform fmt -check -recursive infra/terraform` and `terraform -chdir=infra/terraform validate` as well.
