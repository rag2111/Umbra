# =====================================================================================================================
#  Keyless access everywhere. Role assignments are only made ON resources UMBRA created (Key Vault, Event Hub,
#  storage, Cosmos DB) and on the referenced Foundry accounts (data-plane "OpenAI User" only). Never on the APIM
#  service itself, never on resource groups or subscriptions.
# =====================================================================================================================

locals {
  cosmos_data_contributor_role = "00000000-0000-0000-0000-000000000002"

  assignment_list = concat(
    # ---- APIM system-assigned identity --------------------------------------------------------------------------
    [for name, id in var.apim_cognitive_account_ids : {
      key            = "apim-openai-user-${name}"
      scope          = id
      role           = "Cognitive Services OpenAI User"
      principal      = var.apim_principal_id
      principal_type = "ServicePrincipal"
      enabled        = true
    }],
    [
      {
        key            = "apim-kv-secrets-user"
        scope          = var.key_vault_id
        role           = "Key Vault Secrets User"
        principal      = var.apim_principal_id
        principal_type = "ServicePrincipal"
        enabled        = true
      },
      {
        key            = "apim-eventhub-sender"
        scope          = var.eventhub_id
        role           = "Azure Event Hubs Data Sender"
        principal      = var.apim_principal_id
        principal_type = "ServicePrincipal"
        enabled        = true
      },
    ],
    # ---- Dispatcher user-assigned identity ---------------------------------------------------------------------
    [for name, id in var.dispatcher_cognitive_account_ids : {
      key            = "dispatcher-openai-user-${name}"
      scope          = id
      role           = "Cognitive Services OpenAI User"
      principal      = var.dispatcher_principal_id
      principal_type = "ServicePrincipal"
      enabled        = true
    }],
    [
      {
        key            = "dispatcher-eventhub-receiver"
        scope          = var.eventhub_id
        role           = "Azure Event Hubs Data Receiver"
        principal      = var.dispatcher_principal_id
        principal_type = "ServicePrincipal"
        enabled        = true
      },
      {
        key            = "dispatcher-kv-secrets-user"
        scope          = var.key_vault_id
        role           = "Key Vault Secrets User"
        principal      = var.dispatcher_principal_id
        principal_type = "ServicePrincipal"
        enabled        = true
      },
      # Blob results + Event Hubs checkpoints (Container App Job / KEDA) live in the results account.
      {
        key            = "dispatcher-results-blob"
        scope          = var.results_storage_account_id
        role           = "Storage Blob Data Contributor"
        principal      = var.dispatcher_principal_id
        principal_type = "ServicePrincipal"
        enabled        = true
      },
      {
        key            = "dispatcher-results-table"
        scope          = var.results_storage_account_id
        role           = "Storage Table Data Contributor"
        principal      = var.dispatcher_principal_id
        principal_type = "ServicePrincipal"
        enabled        = var.results_store == "table"
      },
    ],
    # ---- Deployer / operator (evaluators, secret registration, scoreboard publishing) --------------------------
    [
      {
        key            = "deployer-kv-secrets-officer"
        scope          = var.key_vault_id
        role           = "Key Vault Secrets Officer"
        principal      = var.deployer_object_id
        principal_type = null
        enabled        = true
      },
      {
        key            = "deployer-results-blob"
        scope          = var.results_storage_account_id
        role           = "Storage Blob Data Contributor"
        principal      = var.deployer_object_id
        principal_type = null
        enabled        = true
      },
      {
        key            = "deployer-results-table"
        scope          = var.results_storage_account_id
        role           = "Storage Table Data Contributor"
        principal      = var.deployer_object_id
        principal_type = null
        enabled        = var.results_store == "table"
      },
      {
        key            = "deployer-scoreboard-blob"
        scope          = var.scoreboard_storage_account_id
        role           = "Storage Blob Data Contributor"
        principal      = var.deployer_object_id
        principal_type = null
        enabled        = true
      },
      {
        key            = "deployer-eventhub-receiver"
        scope          = var.eventhub_id
        role           = "Azure Event Hubs Data Receiver"
        principal      = var.deployer_object_id
        principal_type = null
        enabled        = true
      },
    ],
    [for name, id in var.judge_account_ids : {
      key            = "deployer-openai-user-${name}"
      scope          = id
      role           = "Cognitive Services OpenAI User"
      principal      = var.deployer_object_id
      principal_type = null
      enabled        = true
    }]
  )

  assignments = { for a in local.assignment_list : a.key => a if a.enabled }

  cosmos_principals = {
    for k, v in {
      dispatcher = var.dispatcher_principal_id
      deployer   = var.deployer_object_id
    } : k => v if var.results_store == "cosmos"
  }
}

resource "azurerm_role_assignment" "this" {
  for_each = local.assignments

  scope                            = each.value.scope
  role_definition_name             = each.value.role
  principal_id                     = each.value.principal
  principal_type                   = each.value.principal_type
  skip_service_principal_aad_check = each.value.principal_type == "ServicePrincipal" ? true : null
  description                      = "UMBRA: ${each.key}"
}

# Cosmos DB data plane RBAC: built-in "Cosmos DB Built-in Data Contributor".
resource "azurerm_cosmosdb_sql_role_assignment" "this" {
  for_each = local.cosmos_principals

  resource_group_name = var.cosmos_resource_group_name
  account_name        = var.cosmos_account_name
  role_definition_id  = "${var.cosmos_account_id}/sqlRoleDefinitions/${local.cosmos_data_contributor_role}"
  principal_id        = each.value
  scope               = var.cosmos_account_id
}
