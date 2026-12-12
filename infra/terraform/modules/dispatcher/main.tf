# =====================================================================================================================
#  Shadow Dispatcher: reads umbra-request/v1 records from Event Hubs (consumer group "dispatcher"), calls every enabled
#  candidate with per-provider retries / concurrency and writes umbra-capture/v1 records to the results store.
#  Identity: one user-assigned identity (Event Hubs receive, Key Vault read, results write, Foundry candidates/judge).
# =====================================================================================================================

locals {
  is_function          = var.hosting == "function"
  is_job               = var.hosting == "containerapp_job"
  checkpoint_container = "umbra-checkpoints"

  # App settings / environment variables read by dispatcher/python (exact names).
  common_settings = {
    UMBRA_CONFIG_B64                            = var.config_b64
    EventHubConnection__fullyQualifiedNamespace = var.eventhub_namespace_fqdn
    EventHubConnection__credential              = "managedidentity"
    EventHubConnection__clientId                = azurerm_user_assigned_identity.dispatcher.client_id
    UMBRA_EVENTHUB_NAME                         = var.eventhub_name
    UMBRA_EVENTHUB_CONSUMER_GROUP               = var.consumer_group
    UMBRA_RESULTS_STORE                         = var.results_store
    UMBRA_RESULTS_ACCOUNT_URL                   = var.results_account_url
    UMBRA_RESULTS_CONTAINER                     = var.results_container
    UMBRA_KEYVAULT_URL                          = var.key_vault_uri
    AZURE_CLIENT_ID                             = azurerm_user_assigned_identity.dispatcher.client_id
    UMBRA_FOUNDRY_ENDPOINTS                     = var.foundry_endpoints_json
    UMBRA_SHADOW_MODE                           = var.shadow_mode
  }

  cosmos_settings = {
    for k, v in {
      UMBRA_COSMOS_ENDPOINT  = var.cosmos_endpoint
      UMBRA_COSMOS_DATABASE  = var.cosmos_database
      UMBRA_COSMOS_CONTAINER = var.cosmos_container
    } : k => v if var.results_store == "cosmos"
  }

  table_settings = {
    for k, v in {
      UMBRA_TABLE_ENDPOINT = var.table_endpoint
      UMBRA_TABLE_NAME     = var.table_name
    } : k => v if var.results_store == "table"
  }

  settings = merge(local.common_settings, local.cosmos_settings, local.table_settings)

  # Flex Consumption host storage through the same user-assigned identity (no storage keys).
  function_settings = merge(local.settings, {
    AzureWebJobsStorage__accountName = var.function_storage_name
    AzureWebJobsStorage__credential  = "managedidentity"
    AzureWebJobsStorage__clientId    = azurerm_user_assigned_identity.dispatcher.client_id
  })

  job_settings = merge(local.settings, {
    UMBRA_CHECKPOINT_ACCOUNT_URL = var.results_account_url
    UMBRA_CHECKPOINT_CONTAINER   = local.checkpoint_container
    UMBRA_JOB_MAX_SECONDS        = "600"
    UMBRA_JOB_IDLE_SECONDS       = "30"
  })

  # KEDA azure-eventhub scaler: unprocessed events per partition, read from the blob checkpoints written by the job
  # (azure-eventhub-checkpointstoreblob => checkpointStrategy blobMetadata). Authenticated with the job identity.
  keda_metadata = {
    eventHubNamespace         = var.eventhub_namespace_name
    eventHubName              = var.eventhub_name
    consumerGroup             = var.consumer_group
    unprocessedEventThreshold = "64"
    storageAccountName        = var.results_storage_account_name
    blobContainer             = local.checkpoint_container
    checkpointStrategy        = "blobMetadata"
  }
}

resource "azurerm_user_assigned_identity" "dispatcher" {
  name                = var.identity_name
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

# =====================================================================================================================
# hosting = function: Azure Functions Flex Consumption (Python 3.11, Event Hub trigger, scale to zero)
# =====================================================================================================================
resource "azurerm_storage_account" "function" {
  count = local.is_function ? 1 : 0

  name                            = var.function_storage_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  # Flex Consumption supports identity-based deployment storage and AzureWebJobsStorage, so keys stay disabled.
  # If your policy forces StorageAccountConnectionString instead, set this to true (documented in README).
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  tags                            = var.tags
}

resource "azurerm_storage_container" "deployment" {
  count = local.is_function ? 1 : 0

  name                  = "app-package"
  storage_account_id    = azurerm_storage_account.function[0].id
  container_access_type = "private"
}

# Host storage (leases, Event Hubs checkpoints) + deployment package: Blob Data Owner for the dispatcher identity.
# Kept here (not in the rbac module) so the function app is only created after the assignment exists.
resource "azurerm_role_assignment" "function_storage" {
  count = local.is_function ? 1 : 0

  scope                            = azurerm_storage_account.function[0].id
  role_definition_name             = "Storage Blob Data Owner"
  principal_id                     = azurerm_user_assigned_identity.dispatcher.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_service_plan" "flex" {
  count = local.is_function ? 1 : 0

  name                = var.function_plan_name
  location            = var.location
  resource_group_name = var.resource_group_name
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = var.tags
}

resource "azurerm_function_app_flex_consumption" "dispatcher" {
  count = local.is_function ? 1 : 0

  name                = var.function_app_name
  location            = var.location
  resource_group_name = var.resource_group_name
  service_plan_id     = azurerm_service_plan.flex[0].id

  storage_container_type            = "blobContainer"
  storage_container_endpoint        = "${azurerm_storage_account.function[0].primary_blob_endpoint}${azurerm_storage_container.deployment[0].name}"
  storage_authentication_type       = "UserAssignedIdentity"
  storage_user_assigned_identity_id = azurerm_user_assigned_identity.dispatcher.id

  runtime_name           = "python"
  runtime_version        = "3.11"
  maximum_instance_count = 40
  instance_memory_in_mb  = 2048
  https_only             = true

  # APPLICATIONINSIGHTS_CONNECTION_STRING is written by the provider from site_config (setting it in app_settings too
  # would fight the provider).
  app_settings = local.function_settings

  # null = no code deployment; use the publish_command output (func azure functionapp publish).
  zip_deploy_file = var.package_path

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.dispatcher.id]
  }

  site_config {
    application_insights_connection_string = var.app_insights_connection_string
  }

  tags = var.tags

  depends_on = [azurerm_role_assignment.function_storage]
}

# azurerm_function_app_flex_consumption (4.x) always writes AzureWebJobsStorage as a connection string, with an empty
# AccountKey when storage_authentication_type is UserAssignedIdentity. The Functions host prefers it over the
# AzureWebJobsStorage__* identity settings and fails with 403 (shared keys are disabled), so the Event Hubs trigger
# never starts. The app settings are re-written through ARM without the key-based entries; replace_triggered_by
# re-applies them whenever azurerm updates the app.
resource "azapi_resource_action" "function_identity_storage" {
  count = local.is_function ? 1 : 0

  type        = "Microsoft.Web/sites/config@2024-04-01"
  resource_id = "${azurerm_function_app_flex_consumption.dispatcher[0].id}/config/appsettings"
  method      = "PUT"

  body = {
    properties = merge(local.function_settings, {
      APPLICATIONINSIGHTS_CONNECTION_STRING = var.app_insights_connection_string
    })
  }

  lifecycle {
    replace_triggered_by = [azurerm_function_app_flex_consumption.dispatcher[0]]
  }
}

# =====================================================================================================================
# hosting = containerapp_job: Container Apps environment + event-driven job (KEDA azure-eventhub scaler)
# =====================================================================================================================
resource "azurerm_storage_container" "checkpoints" {
  count = local.is_job ? 1 : 0

  name                  = local.checkpoint_container
  storage_account_id    = var.results_storage_account_id
  container_access_type = "private"
}

resource "azurerm_container_app_environment" "dispatcher" {
  count = local.is_job ? 1 : 0

  name                       = var.container_env_name
  location                   = var.location
  resource_group_name        = var.resource_group_name
  log_analytics_workspace_id = var.log_analytics_workspace_id
  tags                       = var.tags
}

resource "azurerm_container_app_job" "dispatcher" {
  count = local.is_job ? 1 : 0

  name                         = var.container_job_name
  location                     = var.location
  resource_group_name          = var.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.dispatcher[0].id
  replica_timeout_in_seconds   = 900
  replica_retry_limit          = 1
  tags                         = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.dispatcher.id]
  }

  secret {
    name  = "appinsights-connection-string"
    value = var.app_insights_connection_string
  }

  event_trigger_config {
    parallelism              = 1
    replica_completion_count = 1

    scale {
      min_executions              = 0
      max_executions              = 10
      polling_interval_in_seconds = 30

      # The identity of this rule is set by azapi_update_resource.keda_identity below.
      rules {
        name             = "eventhub"
        custom_rule_type = "azure-eventhub"
        metadata         = local.keda_metadata
      }
    }
  }

  template {
    container {
      name   = "dispatcher"
      image  = var.image
      cpu    = 0.5
      memory = "1Gi"

      dynamic "env" {
        for_each = local.job_settings

        content {
          name  = env.key
          value = env.value
        }
      }

      env {
        name        = "APPLICATIONINSIGHTS_CONNECTION_STRING"
        secret_name = "appinsights-connection-string"
      }
    }
  }
}

# KEDA scale rule authenticated with the job's user-assigned identity (no Event Hubs / storage keys exist).
# azurerm_container_app_job (all 4.x releases covered by "~> 4.20") has no "identity" on scale rules, so the rule is
# re-written through ARM. replace_triggered_by re-applies it whenever azurerm updates the job.
resource "azapi_update_resource" "keda_identity" {
  count = local.is_job ? 1 : 0

  type        = "Microsoft.App/jobs@2025-01-01"
  resource_id = azurerm_container_app_job.dispatcher[0].id

  body = {
    properties = {
      configuration = {
        eventTriggerConfig = {
          scale = {
            rules = [
              {
                name     = "eventhub"
                type     = "azure-eventhub"
                metadata = local.keda_metadata
                auth     = []
                identity = azurerm_user_assigned_identity.dispatcher.id
              }
            ]
          }
        }
      }
    }
  }

  lifecycle {
    replace_triggered_by = [azurerm_container_app_job.dispatcher[0]]
  }
}
