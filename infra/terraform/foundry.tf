# =====================================================================================================================
#  Foundry resources of the production model, of the foundry / fireworks-foundry / baseten-foundry candidates and of
#  the judge (type foundry).
#
#  ./umbra.sh deploy checks every resource group, account, project and deployment the configuration references and
#  writes var.foundry_provision: what is missing (create: true) or already owned by this state. Those are created
#  here and removed by destroy; everything else must exist and is only looked up (data sources), never modified.
#  Without the CLI (plain terraform plan) the variable is empty and every Foundry resource must already exist.
# =====================================================================================================================

locals {
  foundry_create = {
    resource_groups = distinct(var.foundry_provision.resource_groups)
    accounts        = distinct(var.foundry_provision.accounts)
    projects        = distinct(var.foundry_provision.projects)
    deployments     = distinct(var.foundry_provision.deployments)
  }

  # One entry per model the configuration may create: production (type foundry), provisioned candidates and the judge
  # (type foundry; skipped when it uses the same deployment as production or a candidate).
  foundry_targets_models = concat(
    local.production.type == "foundry" ? [{
      role       = "production"
      rg         = local.production.account_rg
      account    = local.production.account_name
      project    = local.production.project_name
      location   = local.production.location
      deployment = local.production.deployment_name
    }] : [],
    [for c in values(local.candidates) : {
      role       = "candidate ${c.id}"
      rg         = c.account_rg
      account    = c.account_name
      project    = c.project_name
      location   = c.location
      deployment = c.deployment_name
    } if c.provisioned]
  )
  judge_deployment_key = local.judge_type == "foundry" && local.judge_account_name != null && local.judge.deployment_name != null ? "${local.judge_account_name}/${local.judge.deployment_name}" : null
  judge_is_target = local.judge_deployment_key != null && !contains(
    [for t in local.foundry_targets_models : "${t.account}/${t.deployment}" if t.account != null && t.deployment != null],
    coalesce(local.judge_deployment_key, "-")
  )
  foundry_targets = concat(local.foundry_targets_models, local.judge_is_target ? [{
    role       = "judge"
    rg         = local.judge_account_rg
    account    = local.judge_account_name
    project    = local.judge.project_name
    location   = local.judge.location
    deployment = local.judge.deployment_name
  }] : [])
  foundry_targets_valid = [for t in local.foundry_targets : t if t.rg != null && t.account != null && t.deployment != null]

  # First target wins for the creation settings of a shared resource group / account.
  foundry_rg_locations   = { for rg, locs in { for t in local.foundry_targets_valid : t.rg => t.location... } : rg => locs[0] }
  foundry_account_specs  = { for name, specs in { for t in local.foundry_targets_valid : t.account => { rg = t.rg, location = t.location }... } : name => specs[0] }
  foundry_project_specs  = { for k, specs in { for t in local.foundry_targets_valid : "${t.account}/${t.project}" => { account = t.account, name = t.project }... if t.project != null } : k => specs[0] }
  foundry_deployment_ids = [for t in local.foundry_targets_valid : "${t.account}/${t.deployment}"]

  # Resource group names as references, so accounts wait for the groups Terraform creates.
  foundry_rg_names = {
    for rg in keys(local.foundry_rg_locations) : rg => (
      rg == local.resource_group.name ? module.core.resource_group_name :
      contains(local.foundry_create.resource_groups, rg) ? azurerm_resource_group.foundry[rg].name : rg
    )
  }

  # Key auth stays disabled on a new account unless a candidate on it uses auth: key.
  foundry_local_auth = { for name in keys(local.foundry_account_specs) : name => anytrue([for c in values(local.candidates) : c.is_foundry && c.account_name == name && c.auth_mode == "header"]) }

  production_deployment_key = local.production.type == "foundry" && local.production.account_name != null ? "${local.production.account_name}/${local.production.deployment_name}" : null
  production_model_version = local.production.model_version != null ? local.production.model_version : (
    local.production_deployment_key == null ? null : lookup(var.foundry_provision.model_versions, local.production_deployment_key, null)
  )
  judge_model_version = local.judge.model_version != null ? local.judge.model_version : (
    local.judge_deployment_key == null ? null : lookup(var.foundry_provision.model_versions, local.judge_deployment_key, null)
  )
}

resource "azurerm_resource_group" "foundry" {
  for_each = toset([for rg in local.foundry_create.resource_groups : rg if contains(keys(local.foundry_rg_locations), rg) && rg != local.resource_group.name])

  name     = each.key
  location = local.foundry_rg_locations[each.key]
  tags     = local.tags
}

# Existing accounts (production, candidates, judge) are only read.
data "azurerm_cognitive_account" "foundry" {
  for_each = { for name, rg in local.foundry_account_refs : name => rg if !contains(local.foundry_create.accounts, name) }

  name                = each.key
  resource_group_name = each.value
}

resource "azurerm_cognitive_account" "foundry" {
  for_each = { for name in local.foundry_create.accounts : name => local.foundry_account_specs[name] if contains(keys(local.foundry_account_specs), name) }

  name                       = each.key
  resource_group_name        = local.foundry_rg_names[each.value.rg]
  location                   = each.value.location
  kind                       = "AIServices"
  sku_name                   = "S0"
  custom_subdomain_name      = each.key
  project_management_enabled = true
  local_auth_enabled         = local.foundry_local_auth[each.key]
  tags                       = local.tags

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_cognitive_account_project" "foundry" {
  for_each = { for k in local.foundry_create.projects : k => local.foundry_project_specs[k] if contains(keys(local.foundry_project_specs), k) }

  name                 = each.value.name
  cognitive_account_id = local.foundry_accounts[each.value.account].id
  location             = local.foundry_accounts[each.value.account].location
  tags                 = local.tags

  identity {
    type = "SystemAssigned"
  }
}

# The production deployment, when missing (candidate deployments live in modules/candidates).
resource "azurerm_cognitive_deployment" "production" {
  count = local.production_deployment_key != null && contains(local.foundry_create.deployments, coalesce(local.production_deployment_key, "-")) ? 1 : 0

  name                 = local.production.deployment_name
  cognitive_account_id = local.foundry_accounts[local.production.account_name].id

  model {
    format  = local.production.model_format
    name    = local.production.model_name
    version = local.production_model_version
  }

  sku {
    name     = local.production.sku
    capacity = local.production.capacity
  }

  depends_on = [azurerm_cognitive_account_project.foundry]
}

# The judge deployment, when missing (judge.type foundry with its own deployment).
resource "azurerm_cognitive_deployment" "judge" {
  count = local.judge_is_target && contains(local.foundry_create.deployments, coalesce(local.judge_deployment_key, "-")) ? 1 : 0

  name                 = local.judge.deployment_name
  cognitive_account_id = local.foundry_accounts[local.judge_account_name].id

  model {
    format  = local.judge.model_format
    name    = local.judge.model_name
    version = local.judge_model_version
  }

  sku {
    name     = local.judge.sku
    capacity = local.judge.capacity
  }

  depends_on = [azurerm_cognitive_account_project.foundry]
}
