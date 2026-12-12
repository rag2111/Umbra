# Subscription: -var subscription_id=..., else umbra.subscription_id in the config, else ARM_SUBSCRIPTION_ID / az login.
provider "azurerm" {
  subscription_id = local.subscription_id
  # Storage accounts have shared keys disabled: the provider must use Entra ID for data-plane calls
  # (service properties, static website, the scoreboard placeholder blob).
  storage_use_azuread = true

  features {
    resource_group {
      prevent_deletion_if_contains_resources = true
    }
    key_vault {
      purge_soft_delete_on_destroy    = false
      recover_soft_deleted_key_vaults = true
    }
    api_management {
      # Only affects an APIM created by UMBRA (apim.mode = new). An existing APIM is a data source and is never destroyed.
      purge_soft_delete_on_destroy = true
      recover_soft_deleted         = true
    }
    cognitive_account {
      # Only affects Foundry accounts created by UMBRA (existing accounts are data sources and are never destroyed):
      # purge them so a later deploy can recreate the same name / custom subdomain.
      purge_soft_delete_on_destroy = true
    }
  }
}

provider "azapi" {
  subscription_id = local.subscription_id
}
