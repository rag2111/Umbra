locals {
  capture_to_storage = var.sink == "storage"
  use_cosmos         = var.results_store == "cosmos"
  use_table          = var.results_store == "table"
}

# ---------------------------------------------------------------------------------------------------------------------
# Event Hubs: Entra ID only (no SAS keys). APIM sends with its managed identity, the dispatcher receives with its
# user-assigned identity. capture.sink = appinsights still deploys Event Hubs (decision D12 in docs/decisions.md):
# App Insights is not a reliable at-least-once queue for the dispatcher.
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_eventhub_namespace" "this" {
  name                          = var.namespace_name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  sku                           = var.sku
  capacity                      = 1
  local_authentication_enabled  = false
  minimum_tls_version           = "1.2"
  public_network_access_enabled = true
  tags                          = var.tags

  lifecycle {
    precondition {
      condition     = var.sku != "Basic"
      error_message = "Event Hubs Basic has no custom consumer groups and no Capture; use Standard or Premium."
    }
  }
}

resource "azurerm_eventhub" "requests" {
  name                = var.eventhub_name
  namespace_name      = azurerm_eventhub_namespace.this.name
  resource_group_name = var.resource_group_name
  partition_count     = var.partitions
  message_retention   = max(1, min(var.retention_days, 7))

  dynamic "capture_description" {
    for_each = local.capture_to_storage ? [1] : []

    content {
      enabled             = true
      encoding            = "Avro"
      interval_in_seconds = 300
      size_limit_in_bytes = 314572800
      skip_empty_archives = true

      destination {
        name                = "EventHubArchive.AzureBlockBlob"
        archive_name_format = "{Namespace}/{EventHub}/{PartitionId}/{Year}/{Month}/{Day}/{Hour}/{Minute}/{Second}"
        blob_container_name = azurerm_storage_container.eventhub_capture[0].name
        storage_account_id  = var.results_storage_account_id
      }
    }
  }
}

resource "azurerm_eventhub_consumer_group" "dispatcher" {
  name                = "dispatcher"
  namespace_name      = azurerm_eventhub_namespace.this.name
  eventhub_name       = azurerm_eventhub.requests.name
  resource_group_name = var.resource_group_name
}

resource "azurerm_eventhub_consumer_group" "evaluator" {
  name                = "evaluator"
  namespace_name      = azurerm_eventhub_namespace.this.name
  eventhub_name       = azurerm_eventhub.requests.name
  resource_group_name = var.resource_group_name
}

# Raw Avro archive of every captured record (capture.sink = storage).
resource "azurerm_storage_container" "eventhub_capture" {
  count = local.capture_to_storage ? 1 : 0

  name                  = "eventhub-capture"
  storage_account_id    = var.results_storage_account_id
  container_access_type = "private"
}

# ---------------------------------------------------------------------------------------------------------------------
# Results store = cosmos: serverless SQL API, Entra ID only, partition key /correlation_id
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_cosmosdb_account" "this" {
  count = local.use_cosmos ? 1 : 0

  name                          = var.cosmos_account_name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  offer_type                    = "Standard"
  kind                          = "GlobalDocumentDB"
  local_authentication_disabled = true
  public_network_access_enabled = true
  tags                          = var.tags

  capabilities {
    name = "EnableServerless"
  }

  consistency_policy {
    consistency_level = "Session"
  }

  geo_location {
    location          = var.location
    failover_priority = 0
  }
}

resource "azurerm_cosmosdb_sql_database" "umbra" {
  count = local.use_cosmos ? 1 : 0

  name                = "umbra"
  resource_group_name = var.resource_group_name
  account_name        = azurerm_cosmosdb_account.this[0].name
}

resource "azurerm_cosmosdb_sql_container" "captures" {
  count = local.use_cosmos ? 1 : 0

  name                = "captures"
  resource_group_name = var.resource_group_name
  account_name        = azurerm_cosmosdb_account.this[0].name
  database_name       = azurerm_cosmosdb_sql_database.umbra[0].name
  partition_key_paths = ["/correlation_id"]
  default_ttl         = var.retention_days * 86400
}

# ---------------------------------------------------------------------------------------------------------------------
# Results store = table: created through ARM (azapi) so no storage shared key / data-plane access is needed.
# ---------------------------------------------------------------------------------------------------------------------
resource "azapi_resource" "captures_table" {
  count = local.use_table ? 1 : 0

  type      = "Microsoft.Storage/storageAccounts/tableServices/tables@2023-05-01"
  name      = "umbracaptures"
  parent_id = "${var.results_storage_account_id}/tableServices/default"
  body = {
    properties = {}
  }
}
