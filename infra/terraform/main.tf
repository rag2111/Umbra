# =====================================================================================================================
#  UMBRA - Shadow-Test Open-Weight Models on Your Real AI Traffic
#
#  Client -> APIM "UMBRA API" -> production Foundry deployment -> client                   (unchanged answer path)
#                 |  inbound  : umbra-shadow-capture (sampling, provider-neutral body)
#                 |  outbound : umbra-capture-log    (log-to-eventhub, non-blocking)
#                 v
#            Event Hub "umbra-requests" -> Shadow Dispatcher -> candidates -> results store (Blob / Cosmos / Table)
#  apim.shadow.mode = apim-fanout: APIM itself sends send-one-way-request copies to the "umbra-candidates" API.
#
#  Everything is driven by var.config_path (config/umbra.config.yaml). Existing APIM / Foundry resources are data
#  sources; missing Foundry resources of production and candidates are created by foundry.tf (var.foundry_provision).
# =====================================================================================================================

data "azurerm_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 5
  lower   = true
  upper   = false
  numeric = true
  special = false
}

# Fail fast with readable errors for configuration mistakes the JSON schema cannot express.
resource "terraform_data" "config_validation" {
  input = sha1(file(var.config_path))

  lifecycle {
    precondition {
      condition     = contains(["existing", "new"], local.apim.mode)
      error_message = "apim.mode must be \"existing\" or \"new\"."
    }
    precondition {
      condition     = contains(["eventhub", "apim-fanout"], local.apim.shadow_mode)
      error_message = "apim.shadow.mode must be \"eventhub\" or \"apim-fanout\"."
    }
    precondition {
      condition     = contains(["function", "containerapp_job"], local.dispatcher.hosting)
      error_message = "dispatcher.hosting must be \"function\" or \"containerapp_job\"."
    }
    precondition {
      condition     = contains(["blob", "cosmos", "table"], local.capture.results_store)
      error_message = "capture.results_store must be blob, cosmos or table."
    }
    precondition {
      condition     = contains(["eventhub", "storage", "appinsights"], local.capture.sink)
      error_message = "capture.sink must be eventhub, storage or appinsights."
    }
    precondition {
      condition     = local.capture.eh_sku != "Basic"
      error_message = "capture.event_hub.sku = Basic is not supported: UMBRA needs the consumer groups \"dispatcher\" and \"evaluator\" (Standard or Premium)."
    }
    precondition {
      condition     = local.production.type != "foundry" || (local.production.account_name != null && local.production.account_rg != null)
      error_message = "production.type = foundry requires production.foundry_account_name and production.foundry_resource_group."
    }
    precondition {
      condition     = local.production.type != "external" || local.production.base_url != null
      error_message = "production.type = external requires production.base_url."
    }
    precondition {
      condition     = alltrue([for c in values(local.candidates_in) : contains(local.candidate_types, c.type)])
      error_message = "candidates[].type must be foundry, fireworks-foundry, baseten-foundry, custom-foundry or external."
    }
    precondition {
      condition     = alltrue([for c in values(local.candidates_in) : !c.provisioned || (c.account_name != null && c.account_rg != null && c.deployment_name != null && c.model_name != null)])
      error_message = "foundry, fireworks-foundry and baseten-foundry candidates need deployment_name, model_name and a Foundry account (foundry_account_name / foundry_resource_group, defaulting to the production account)."
    }
    precondition {
      condition = alltrue([for c in values(local.candidates_in) : c.type != "custom-foundry" || (
        c.base_url != null ? c.model != null : (c.account_name != null && c.account_rg != null && c.deployment_name != null)
      )])
      error_message = "custom-foundry candidates need either base_url + model (managed compute endpoint) or deployment_name on a Foundry account (defaulting to the production account)."
    }
    precondition {
      condition     = alltrue([for c in values(local.candidates_in) : c.type != "external" || (c.base_url != null && c.model != null)])
      error_message = "external candidates need base_url and model."
    }
    precondition {
      condition     = alltrue([for c in values(local.candidates_in) : c.provisioned || c.create_raw != true])
      error_message = "create: true applies only to foundry, fireworks-foundry and baseten-foundry candidates (custom-foundry and external are never created)."
    }
    precondition {
      condition     = length(local.candidates_enabled) == length(distinct([for c in local.candidates_enabled : tostring(c.id)]))
      error_message = "Candidate ids must be unique."
    }
    precondition {
      condition     = length(distinct(local.foundry_deployment_ids)) == length(local.foundry_deployment_ids)
      error_message = "Production and foundry / fireworks-foundry / baseten-foundry candidates must use distinct deployments (account + deployment_name)."
    }
    precondition {
      condition     = alltrue([for name, rgs in local.foundry_account_rgs : length(distinct([for rg in rgs : lower(rg)])) == 1])
      error_message = "A Foundry account name is referenced with different resource groups (foundry_resource_group)."
    }
    precondition {
      condition = alltrue(concat(
        [for rg in local.foundry_create.resource_groups : contains(keys(local.foundry_rg_locations), rg) && rg != local.resource_group.name],
        [for a in local.foundry_create.accounts : contains(keys(local.foundry_account_specs), a)],
        [for p in local.foundry_create.projects : contains(keys(local.foundry_project_specs), p)],
        [for d in local.foundry_create.deployments : contains(local.foundry_deployment_ids, d)]
      ))
      error_message = "var.foundry_provision lists Foundry resources the configuration does not reference - rerun ./umbra.sh deploy to regenerate it."
    }
    precondition {
      condition     = local.judge_type != "foundry" || local.judge_account_name != null
      error_message = "judge.type = foundry requires judge.foundry_account_name (or a Foundry production account to default to)."
    }
  }
}

# ---------------------------------------------------------------------------------------------------------------------
# Core: resource group, Log Analytics, Application Insights, Key Vault, results storage
# ---------------------------------------------------------------------------------------------------------------------
module "core" {
  source = "./modules/core"

  create_resource_group              = local.resource_group.create
  resource_group_name                = local.resource_group.name
  location                           = local.location
  tags                               = local.tags
  tenant_id                          = data.azurerm_client_config.current.tenant_id
  log_analytics_name                 = local.names.log_analytics
  app_insights_name                  = local.names.app_insights
  key_vault_name                     = local.names.key_vault
  results_storage_name               = local.names.results_storage
  retention_days                     = local.capture.retention_days
  key_vault_purge_protection_enabled = var.key_vault_purge_protection_enabled
  # Event Hubs Capture (capture.sink = storage) writes with the service's own access and needs shared keys.
  results_shared_key_enabled = local.capture.sink == "storage"
}

# ---------------------------------------------------------------------------------------------------------------------
# Capture: Event Hubs namespace + hub + consumer groups, optional Capture (Avro), Cosmos DB / Table results store
# ---------------------------------------------------------------------------------------------------------------------
module "capture" {
  source = "./modules/capture"

  resource_group_name        = module.core.resource_group_name
  location                   = local.location
  tags                       = local.tags
  namespace_name             = local.names.eventhub_namespace
  sku                        = local.capture.eh_sku
  partitions                 = local.capture.eh_partitions
  eventhub_name              = local.capture.eh_name
  retention_days             = local.capture.retention_days
  sink                       = local.capture.sink
  results_store              = local.capture.results_store
  results_storage_account_id = module.core.results_storage_account_id
  cosmos_account_name        = local.names.cosmos_account
}

# ---------------------------------------------------------------------------------------------------------------------
# API Management: new service, or lookup of an existing one + UMBRA-only objects
# ---------------------------------------------------------------------------------------------------------------------
module "apim" {
  source = "./modules/apim"

  mode                       = local.apim.mode
  name                       = local.apim.name
  resource_group_name        = local.apim_resource_group
  location                   = local.location
  tags                       = local.tags
  sku                        = local.apim.sku
  sku_capacity               = local.apim.sku_capacity
  publisher_email            = local.apim.publisher_email
  publisher_name             = local.apim.publisher_name
  api_path                   = local.apim.api_path
  shadow_enabled             = local.apim.shadow_enabled
  shadow_mode                = local.apim.shadow_mode
  sampling_percent           = local.apim.sampling_percent
  include_operations         = local.apim.include_operations
  redact_pii                 = local.apim.redact_pii
  max_body_chars             = local.apim.max_body_chars
  production_type            = local.production.type
  production_deployment      = local.production.deployment_name
  policies_dir               = "${path.module}/policies"
  candidates                 = local.candidates
  eventhub_name              = module.capture.eventhub_name
  eventhub_namespace_name    = module.capture.namespace_name
  eventhub_namespace_id      = module.capture.namespace_id
  log_analytics_workspace_id = module.core.log_analytics_workspace_id
  dependency_ids             = concat(module.production_backend.created_ids, module.candidates.created_ids, azurerm_cognitive_deployment.production[*].id)
  rbac_ready                 = module.rbac.ready
}

# ---------------------------------------------------------------------------------------------------------------------
# Production backend "umbra-production" (Foundry account - existing or created by foundry.tf -, or external URL)
# ---------------------------------------------------------------------------------------------------------------------
module "production_backend" {
  source = "./modules/production_backend"

  type                               = local.production.type
  account_name                       = local.production.account_name
  account_id                         = local.production.type == "foundry" ? local.foundry_accounts[local.production.account_name].id : null
  account_endpoint                   = local.production.type == "foundry" ? local.foundry_accounts[local.production.account_name].endpoint : null
  base_url                           = local.production.base_url
  api_key_secret_id                  = local.production.api_key_secret == null ? null : lookup(module.candidates.secret_versionless_ids, local.production.api_key_secret, null)
  api_management_name                = module.apim.api_management_name
  api_management_resource_group_name = module.apim.resource_group_name
  rbac_ready                         = module.rbac.ready
}

# ---------------------------------------------------------------------------------------------------------------------
# Candidates: APIM backends umbra-cand-<id>, Key Vault placeholders, optional Foundry deployments
# ---------------------------------------------------------------------------------------------------------------------
module "candidates" {
  source = "./modules/candidates"

  candidates                         = local.candidates
  foundry_accounts                   = local.foundry_accounts
  key_vault_id                       = module.core.key_vault_id
  secret_names                       = local.secret_names
  api_management_name                = module.apim.api_management_name
  api_management_resource_group_name = module.apim.resource_group_name
  create_apim_named_values           = local.apim.shadow_mode == "apim-fanout"
  rbac_ready                         = module.rbac.ready
  foundry_projects_ready             = [for p in azurerm_cognitive_account_project.foundry : p.id]
  tags                               = local.tags
}

# ---------------------------------------------------------------------------------------------------------------------
# Shadow Dispatcher: Flex Consumption Function (default) or event-driven Container App Job
# ---------------------------------------------------------------------------------------------------------------------
module "dispatcher" {
  source = "./modules/dispatcher"

  hosting                        = local.dispatcher.hosting
  resource_group_name            = module.core.resource_group_name
  location                       = local.location
  tags                           = local.tags
  identity_name                  = local.names.dispatcher_identity
  function_app_name              = local.names.function_app
  function_plan_name             = local.names.function_plan
  function_storage_name          = local.names.function_storage
  container_env_name             = local.names.container_env
  container_job_name             = local.names.container_job
  image                          = local.dispatcher.image
  package_path                   = var.dispatcher_package_path
  config_b64                     = base64encode(file(var.config_path))
  shadow_mode                    = local.apim.shadow_mode
  eventhub_namespace_name        = module.capture.namespace_name
  eventhub_namespace_fqdn        = module.capture.namespace_fqdn
  eventhub_name                  = module.capture.eventhub_name
  consumer_group                 = module.capture.dispatcher_consumer_group
  results_store                  = local.capture.results_store
  results_storage_account_id     = module.core.results_storage_account_id
  results_storage_account_name   = module.core.results_storage_account_name
  results_account_url            = module.core.results_blob_endpoint
  results_container              = module.core.captures_container_name
  cosmos_endpoint                = module.capture.cosmos_endpoint
  cosmos_database                = module.capture.cosmos_database_name
  cosmos_container               = module.capture.cosmos_container_name
  table_endpoint                 = module.core.results_table_endpoint
  table_name                     = module.capture.table_name
  key_vault_uri                  = module.core.key_vault_uri
  foundry_endpoints_json         = jsonencode({ for k, a in local.foundry_accounts : k => a.endpoint })
  app_insights_connection_string = module.core.application_insights_connection_string
  log_analytics_workspace_id     = module.core.log_analytics_workspace_id
}

# ---------------------------------------------------------------------------------------------------------------------
# Scoreboard hosting: separate storage account with a static website
# ---------------------------------------------------------------------------------------------------------------------
module "scoreboard_hosting" {
  source = "./modules/scoreboard_hosting"

  storage_account_name = local.names.scoreboard_storage
  resource_group_name  = module.core.resource_group_name
  location             = local.location
  tags                 = local.tags
  environment          = local.environment
  rbac_ready           = module.rbac.ready
}

# ---------------------------------------------------------------------------------------------------------------------
# RBAC: keyless everywhere. Never assigns a role ON the APIM service or changes the Foundry accounts themselves.
# ---------------------------------------------------------------------------------------------------------------------
module "rbac" {
  source = "./modules/rbac"

  apim_principal_id  = module.apim.principal_id
  deployer_object_id = data.azurerm_client_config.current.object_id
  # Production account (managed identity auth) + every Foundry candidate account.
  apim_cognitive_account_ids = {
    for k, a in local.foundry_accounts : k => a.id
    if(local.production.type == "foundry" && k == local.production.account_name) || contains(local.candidate_foundry_account_names, k)
  }
  dispatcher_principal_id = module.dispatcher.principal_id
  # Foundry candidates + judge account.
  dispatcher_cognitive_account_ids = { for k, a in local.foundry_accounts : k => a.id if contains(local.candidate_foundry_account_names, k) || k == local.judge_account_name }
  judge_account_ids                = { for k, a in local.foundry_accounts : k => a.id if k == local.judge_account_name }
  key_vault_id                     = module.core.key_vault_id
  eventhub_id                      = module.capture.eventhub_id
  results_storage_account_id       = module.core.results_storage_account_id
  scoreboard_storage_account_id    = module.scoreboard_hosting.storage_account_id
  results_store                    = local.capture.results_store
  cosmos_account_id                = module.capture.cosmos_account_id
  cosmos_account_name              = module.capture.cosmos_account_name
  cosmos_resource_group_name       = module.core.resource_group_name
}

# ---------------------------------------------------------------------------------------------------------------------
# Observability: "UMBRA - Shadow traffic" workbook on Application Insights
# ---------------------------------------------------------------------------------------------------------------------
module "observability" {
  source = "./modules/observability"

  resource_group_name     = module.core.resource_group_name
  location                = local.location
  tags                    = local.tags
  application_insights_id = module.core.application_insights_id
}
