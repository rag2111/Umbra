locals {
  # Foundry candidates (every *-foundry type without base_url) use the OpenAI v1 API of the account; body.model = deployment name.
  backend_urls = {
    for id, c in var.candidates : id => (
      c.is_foundry ? "https://${var.foundry_accounts[c.account_name].subdomain}.openai.azure.com/openai/v1" : c.base_url
    )
  }

  deployments_to_create = { for id, c in var.candidates : id => c if c.is_foundry && c.create }

  # apim-fanout only: candidates APIM authenticates to with a Key Vault backed key.
  apim_keyed_candidates = { for id, c in var.candidates : id => c if var.create_apim_named_values && c.auth_mode == "header" && c.secret_name != null }
}

resource "terraform_data" "rbac_ready" {
  input = var.rbac_ready
}

resource "terraform_data" "foundry_projects_ready" {
  input = var.foundry_projects_ready
}

# ---------------------------------------------------------------------------------------------------------------------
# Key Vault placeholders. Terraform never knows the real key: set it with
#   az keyvault secret set --vault-name <kv> --name <secret> --value <key>     (or ./umbra.sh provider register)
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_key_vault_secret" "placeholder" {
  for_each = toset(var.secret_names)

  name         = each.value
  value        = "REPLACE_ME"
  key_vault_id = var.key_vault_id
  content_type = "umbra-provider-key"
  tags         = var.tags

  lifecycle {
    ignore_changes = [value, tags]
  }

  depends_on = [terraform_data.rbac_ready]
}

# ---------------------------------------------------------------------------------------------------------------------
# Candidate deployments Terraform owns (missing when deploy checked them, candidate create: true). The account,
# project and resource group are existing or created by the root foundry.tf.
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_cognitive_deployment" "candidate" {
  for_each = local.deployments_to_create

  name                 = each.value.deployment_name
  cognitive_account_id = var.foundry_accounts[each.value.account_name].id

  model {
    format  = each.value.model_format
    name    = each.value.model_name
    version = each.value.model_version
  }

  sku {
    name     = each.value.sku
    capacity = each.value.capacity
  }

  depends_on = [terraform_data.foundry_projects_ready]
}

# ---------------------------------------------------------------------------------------------------------------------
# APIM backends umbra-cand-<id> (used by the umbra-candidates API in apim-fanout mode; harmless in eventhub mode and
# documents every candidate endpoint in the gateway)
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_api_management_backend" "candidate" {
  for_each = var.candidates

  name                = "umbra-cand-${each.key}"
  api_management_name = var.api_management_name
  resource_group_name = var.api_management_resource_group_name
  protocol            = "http"
  url                 = local.backend_urls[each.key]
  description         = "UMBRA candidate ${each.key} (${each.value.provider_type})"

  depends_on = [azurerm_cognitive_deployment.candidate]
}

# Key Vault backed named values umbra-cand-<id>-key, referenced by the umbra-candidates API policy (apim-fanout).
resource "azurerm_api_management_named_value" "candidate_key" {
  for_each = local.apim_keyed_candidates

  name                = "umbra-cand-${each.key}-key"
  display_name        = "umbra-cand-${each.key}-key"
  api_management_name = var.api_management_name
  resource_group_name = var.api_management_resource_group_name
  secret              = true
  tags                = ["umbra"]

  value_from_key_vault {
    secret_id = azurerm_key_vault_secret.placeholder[each.value.secret_name].versionless_id
  }

  depends_on = [terraform_data.rbac_ready]
}
