resource "azurerm_resource_group" "this" {
  count = var.create_resource_group ? 1 : 0

  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

data "azurerm_resource_group" "existing" {
  count = var.create_resource_group ? 0 : 1

  name = var.resource_group_name
}

locals {
  resource_group_name = one(concat(azurerm_resource_group.this[*].name, data.azurerm_resource_group.existing[*].name))
  resource_group_id   = one(concat(azurerm_resource_group.this[*].id, data.azurerm_resource_group.existing[*].id))
}

# ---------------------------------------------------------------------------------------------------------------------
# Log Analytics + workspace-based Application Insights
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_log_analytics_workspace" "this" {
  name                = var.log_analytics_name
  location            = var.location
  resource_group_name = local.resource_group_name
  sku                 = "PerGB2018"
  retention_in_days   = max(30, var.retention_days)
  tags                = var.tags
}

resource "azurerm_application_insights" "this" {
  name                = var.app_insights_name
  location            = var.location
  resource_group_name = local.resource_group_name
  workspace_id        = azurerm_log_analytics_workspace.this.id
  application_type    = "web"
  tags                = var.tags
}

# ---------------------------------------------------------------------------------------------------------------------
# Key Vault (RBAC authorization) - provider keys for Fireworks / Baseten / self-hosted candidates
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_key_vault" "this" {
  name                          = var.key_vault_name
  location                      = var.location
  resource_group_name           = local.resource_group_name
  tenant_id                     = var.tenant_id
  sku_name                      = "standard"
  enable_rbac_authorization     = true
  soft_delete_retention_days    = 7
  purge_protection_enabled      = var.key_vault_purge_protection_enabled
  public_network_access_enabled = true
  tags                          = var.tags
}

# ---------------------------------------------------------------------------------------------------------------------
# Results storage: "captures" (dispatcher umbra-capture/v1 records) and "results" (evaluator runs / scoreboards)
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_storage_account" "results" {
  name                            = var.results_storage_name
  location                        = var.location
  resource_group_name             = local.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  # Keyless by default (Entra ID only). Event Hubs Capture is the one feature that still needs shared keys.
  shared_access_key_enabled       = var.results_shared_key_enabled
  default_to_oauth_authentication = true
  tags                            = var.tags
}

resource "azurerm_storage_container" "captures" {
  name                  = "captures"
  storage_account_id    = azurerm_storage_account.results.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "results" {
  name                  = "results"
  storage_account_id    = azurerm_storage_account.results.id
  container_access_type = "private"
}

resource "azurerm_storage_management_policy" "results" {
  storage_account_id = azurerm_storage_account.results.id

  rule {
    name    = "umbra-retention"
    enabled = true

    filters {
      blob_types = ["blockBlob", "appendBlob"]
    }

    actions {
      base_blob {
        delete_after_days_since_modification_greater_than = var.retention_days
      }
    }
  }
}
