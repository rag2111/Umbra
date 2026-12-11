# The production Foundry account and deployment are only READ. UMBRA never creates, modifies or deletes them.
data "azurerm_cognitive_account" "production" {
  count = var.type == "foundry" ? 1 : 0

  name                = var.account_name
  resource_group_name = var.account_resource_group
}

locals {
  # Azure OpenAI data plane: <endpoint>openai -> /deployments/{id}/chat/completions?api-version=... and /v1/...
  foundry_url = one([for a in data.azurerm_cognitive_account.production : "${trimsuffix(a.endpoint, "/")}/openai"])
  backend_url = var.type == "foundry" ? local.foundry_url : var.base_url
}

resource "terraform_data" "rbac_ready" {
  input = var.rbac_ready
}

resource "azurerm_api_management_backend" "production" {
  name                = "umbra-production"
  api_management_name = var.api_management_name
  resource_group_name = var.api_management_resource_group_name
  protocol            = "http"
  url                 = local.backend_url
  description         = var.type == "foundry" ? "UMBRA production: ${var.account_name} (managed identity)" : "UMBRA production: external endpoint"

  lifecycle {
    precondition {
      condition     = local.backend_url != null && local.backend_url != ""
      error_message = "The production backend URL is empty: set production.foundry_account_name (foundry) or production.base_url (external)."
    }
  }
}

# External production: key from Key Vault (secret production.api_key_secret), injected by the UMBRA API policy.
resource "azurerm_api_management_named_value" "production_key" {
  count = var.type == "external" ? 1 : 0

  name                = "umbra-production-key"
  display_name        = "umbra-production-key"
  api_management_name = var.api_management_name
  resource_group_name = var.api_management_resource_group_name
  secret              = true
  tags                = ["umbra"]

  value_from_key_vault {
    secret_id = var.api_key_secret_id
  }

  depends_on = [terraform_data.rbac_ready]
}
