locals {
  # ---------------------------------------------------------------------------------------------------------------
  # The ONE configuration file. Every optional key is read with try() and the default documented in
  # config/umbra.config.example.yaml; required keys (see config/umbra.schema.json) are read directly.
  # ---------------------------------------------------------------------------------------------------------------
  cfg = yamldecode(file(var.config_path))

  environment     = tostring(local.cfg.umbra.environment)
  location        = tostring(local.cfg.umbra.location)
  name_prefix     = try(tostring(local.cfg.umbra.name_prefix), "umbra")
  subscription_id = var.subscription_id != null ? var.subscription_id : try(tostring(local.cfg.umbra.subscription_id), null)

  resource_group = {
    create = try(tobool(local.cfg.umbra.resource_group.create), true)
    name   = tostring(local.cfg.umbra.resource_group.name)
  }

  tags = merge(
    { for k, v in try(local.cfg.umbra.tags, {}) : k => tostring(v) },
    {
      "umbra"             = "true"
      "umbra-environment" = local.environment
      "managed-by"        = "terraform"
    }
  )

  # ---------------------------------------------------------------------------------------------------------------
  # Naming: <prefix>-<env>-<type>-<suffix>; storage accounts lowercase without dashes (<= 24); Key Vault <= 24.
  # ---------------------------------------------------------------------------------------------------------------
  suffix       = random_string.suffix.result
  base         = "${local.name_prefix}-${local.environment}"
  base_kv      = trim(substr(local.base, 0, 15), "-")
  base_app     = trim(substr(local.base, 0, 20), "-")
  base_compact = substr(replace(local.base, "-", ""), 0, 17)

  names = {
    log_analytics       = "${local.base}-log-${local.suffix}"
    app_insights        = "${local.base}-appi-${local.suffix}"
    key_vault           = "${local.base_kv}-kv-${local.suffix}"
    results_storage     = "${local.base_compact}st${local.suffix}"
    scoreboard_storage  = "${local.base_compact}sb${local.suffix}"
    function_storage    = "${local.base_compact}fn${local.suffix}"
    eventhub_namespace  = "${local.base}-evhns-${local.suffix}"
    cosmos_account      = "${local.base}-cosmos-${local.suffix}"
    dispatcher_identity = "${local.base}-id-${local.suffix}"
    function_plan       = "${local.base}-asp-${local.suffix}"
    function_app        = "${local.base_app}-func-${local.suffix}"
    container_env       = "${local.base_app}-cae-${local.suffix}"
    container_job       = "${local.base_app}-job-${local.suffix}"
  }

  # ---------------------------------------------------------------------------------------------------------------
  # Production model. type foundry: resource group / account / project / deployment are looked up when they exist
  # and created by foundry.tf when ./umbra.sh deploy lists them in var.foundry_provision (create: true).
  # ---------------------------------------------------------------------------------------------------------------
  production_type = try(tostring(local.cfg.production.type), "foundry")
  production = {
    type            = local.production_type
    account_name    = local.production_type == "foundry" ? try(tostring(local.cfg.production.foundry_account_name), null) : null
    account_rg      = local.production_type == "foundry" ? try(tostring(local.cfg.production.foundry_resource_group), null) : null
    project_name    = local.production_type == "foundry" ? try(tostring(local.cfg.production.project_name), null) : null
    location        = try(tostring(local.cfg.production.location), local.location)
    create          = try(tobool(local.cfg.production.create), true)
    deployment_name = tostring(local.cfg.production.deployment_name)
    model_name      = tostring(local.cfg.production.model_name)
    model_format    = try(tostring(local.cfg.production.model_format), "OpenAI")
    model_version   = try(tostring(local.cfg.production.model_version), null)
    sku             = try(tostring(local.cfg.production.sku), "GlobalStandard")
    capacity        = try(tonumber(local.cfg.production.capacity), 1)
    base_url        = try(trimsuffix(tostring(local.cfg.production.base_url), "/"), null)
    api_key_secret  = local.production_type == "external" ? try(tostring(local.cfg.production.api_key_secret), "production-api-key") : null
  }

  # ---------------------------------------------------------------------------------------------------------------
  # API Management
  # ---------------------------------------------------------------------------------------------------------------
  apim = {
    mode               = tostring(local.cfg.apim.mode)
    name               = tostring(local.cfg.apim.name)
    resource_group     = tostring(local.cfg.apim.resource_group)
    sku                = try(tostring(local.cfg.apim.sku), "Developer")
    sku_capacity       = try(tonumber(local.cfg.apim.sku_capacity), 1)
    publisher_email    = try(tostring(local.cfg.apim.publisher_email), "umbra@example.com")
    publisher_name     = try(tostring(local.cfg.apim.publisher_name), "UMBRA")
    api_path           = trim(tostring(local.cfg.apim.api_path), "/")
    shadow_enabled     = try(tobool(local.cfg.apim.shadow.enabled), true)
    shadow_mode        = try(tostring(local.cfg.apim.shadow.mode), "eventhub")
    sampling_percent   = try(tonumber(local.cfg.apim.shadow.sampling_percent), 100)
    include_operations = try([for o in local.cfg.apim.shadow.include_operations : tostring(o)], ["chat/completions"])
    redact_pii         = try(tobool(local.cfg.apim.shadow.redact_pii), false)
    max_body_chars     = try(tonumber(local.cfg.apim.shadow.max_body_chars), 60000)
  }

  # A new APIM placed in the UMBRA resource group must wait for that group to exist.
  apim_resource_group = local.apim.mode == "new" && local.apim.resource_group == local.resource_group.name ? module.core.resource_group_name : local.apim.resource_group

  # ---------------------------------------------------------------------------------------------------------------
  # Capture / results / dispatcher
  # ---------------------------------------------------------------------------------------------------------------
  capture = {
    sink           = try(tostring(local.cfg.capture.sink), "eventhub")
    retention_days = try(tonumber(local.cfg.capture.retention_days), 30)
    results_store  = try(tostring(local.cfg.capture.results_store), "blob")
    eh_sku         = try(tostring(local.cfg.capture.event_hub.sku), "Standard")
    eh_partitions  = try(tonumber(local.cfg.capture.event_hub.partitions), 4)
    eh_name        = try(tostring(local.cfg.capture.event_hub.name), "umbra-requests")
  }

  dispatcher = {
    hosting                 = try(tostring(local.cfg.dispatcher.hosting), "function")
    default_timeout_seconds = try(tonumber(local.cfg.dispatcher.default_timeout_seconds), 120)
    image                   = try(tostring(local.cfg.dispatcher.image), "ghcr.io/umbra-ai/umbra-dispatcher:latest")
  }

  # ---------------------------------------------------------------------------------------------------------------
  # Candidates: two passes. Pass 1 reads raw keys with try() and applies the production defaults; pass 2 derives
  # auth, model and APIM rendering inputs.
  #   foundry | fireworks-foundry | baseten-foundry : Foundry deployment; resource group / account / project /
  #                                                   deployment created when missing (create: true, default)
  #   custom-foundry : existing Foundry deployment (fine-tuned) or managed compute endpoint (base_url); never created
  #   external       : any OpenAI-compatible endpoint (base_url + model)
  # ---------------------------------------------------------------------------------------------------------------
  foundry_provisioned_types = ["foundry", "fireworks-foundry", "baseten-foundry"]
  candidate_types           = concat(local.foundry_provisioned_types, ["custom-foundry", "external"])
  candidate_model_formats   = { "foundry" = "OpenAI", "fireworks-foundry" = "Fireworks", "baseten-foundry" = "Baseten" }

  candidates_enabled = [for c in try(local.cfg.candidates, []) : c if try(tobool(c.enabled), true)]

  candidates_in = {
    for c in local.candidates_enabled : tostring(c.id) => {
      id              = tostring(c.id)
      type            = tostring(c.type)
      provisioned     = contains(local.foundry_provisioned_types, tostring(c.type))
      is_foundry      = contains(local.foundry_provisioned_types, tostring(c.type)) || (tostring(c.type) == "custom-foundry" && try(c.base_url, null) == null)
      account_name    = try(tostring(c.foundry_account_name), local.production.account_name)
      account_rg      = try(tostring(c.foundry_resource_group), local.production.account_rg)
      project_name    = try(tostring(c.project_name), local.production.project_name)
      location        = try(tostring(c.location), local.production.location)
      deployment_name = try(tostring(c.deployment_name), null)
      model           = try(tostring(c.model), null)
      model_name      = try(tostring(c.model_name), null)
      base_url        = try(trimsuffix(tostring(c.base_url), "/"), null)
      auth_string     = try(tostring(c.auth), null)
      auth_header     = try(tostring(c.auth.header), null)
      auth_secret     = try(tostring(c.auth.secret), null)
      auth_prefix     = try(tostring(c.auth.prefix), null)
      api_key_secret  = try(tostring(c.api_key_secret), null)
      create_raw      = try(tobool(c.create), null)
      model_format    = try(tostring(c.model_format), null)
      model_version   = try(tostring(c.model_version), null)
      sku             = try(tostring(c.sku), "GlobalStandard")
      capacity        = try(tonumber(c.capacity), 50)
      timeout_seconds = try(tonumber(c.timeout_seconds), local.dispatcher.default_timeout_seconds)
      min_max_tokens  = try(tonumber(c.min_max_tokens), 0)
      overrides_json  = try(jsonencode(c.request_overrides), "{}")
    }
  }

  candidates = {
    for id, c in local.candidates_in : id => {
      id            = id
      provider_type = c.type
      is_foundry    = c.is_foundry
      provisioned   = c.provisioned
      account_name  = c.is_foundry ? c.account_name : null
      account_rg    = c.is_foundry ? c.account_rg : null
      project_name  = c.provisioned ? c.project_name : null
      location      = c.provisioned ? c.location : null
      # create: true lets deploy create the missing pieces; `create` below says whether Terraform owns the deployment.
      create_allowed = c.provisioned && (c.create_raw == null ? true : c.create_raw)
      create_raw     = c.create_raw
      deploy_key     = c.provisioned && c.account_name != null && c.deployment_name != null ? "${c.account_name}/${c.deployment_name}" : null
      # Foundry: the deployment name is the model id in the OpenAI v1 API; elsewhere the provider model id.
      model           = c.is_foundry ? coalesce(c.deployment_name, c.model, id) : coalesce(c.model, id)
      deployment_name = c.deployment_name
      base_url        = c.base_url
      # Secret holding the provider key (Key Vault secret name), null = keyless (managed identity) or no auth.
      secret_name = (
        c.is_foundry ? (c.auth_string == "key" ? coalesce(c.api_key_secret, "${id}-api-key") : null) :
        c.auth_string == "none" || c.auth_header == "none" ? null :
        c.auth_secret != null ? c.auth_secret :
        c.api_key_secret != null ? c.api_key_secret : "${id}-api-key"
      )
      auth_mode = (
        c.is_foundry ? (c.auth_string == "key" ? "header" : "managed_identity") :
        c.auth_string == "none" || c.auth_header == "none" ? "none" : "header"
      )
      auth_header = c.is_foundry ? "api-key" : coalesce(c.auth_header, "Authorization")
      auth_prefix = c.is_foundry ? "" : (c.auth_prefix != null ? c.auth_prefix : "Bearer ")
      create = (
        c.provisioned && c.account_name != null && c.deployment_name != null &&
        contains(var.foundry_provision.deployments, "${coalesce(c.account_name, "-")}/${coalesce(c.deployment_name, "-")}")
      )
      model_format    = c.model_format != null ? c.model_format : lookup(local.candidate_model_formats, c.type, "OpenAI")
      model_name      = coalesce(c.model_name, c.model, c.deployment_name, id)
      model_version   = c.model_version != null ? c.model_version : lookup(var.foundry_provision.model_versions, "${coalesce(c.account_name, "-")}/${coalesce(c.deployment_name, "-")}", null)
      sku             = c.sku
      capacity        = c.capacity
      timeout_seconds = floor(c.timeout_seconds)
      min_max_tokens  = floor(c.min_max_tokens)
      overrides_b64   = base64encode(c.overrides_json == "null" ? "{}" : c.overrides_json)
    }
  }

  # Key Vault secret placeholders (names only, values are set out of band - never stored in Terraform state).
  secret_names = sort(distinct(compact(concat(
    [for c in values(local.candidates) : c.secret_name == null ? "" : c.secret_name],
    [local.production.api_key_secret == null ? "" : local.production.api_key_secret]
  ))))

  # ---------------------------------------------------------------------------------------------------------------
  # Judge + every Foundry account referenced (production, candidates, judge): looked up, or created by foundry.tf.
  # judge.type foundry: resource group / account / project / deployment default to production and are created when
  # missing (create: true, default), like production.
  # ---------------------------------------------------------------------------------------------------------------
  judge_type         = try(tostring(local.cfg.judge.type), "mock")
  judge_account_name = local.judge_type == "foundry" ? try(tostring(local.cfg.judge.foundry_account_name), local.production.account_name) : null
  judge_account_rg   = local.judge_type == "foundry" ? try(tostring(local.cfg.judge.foundry_resource_group), local.production.account_rg) : null
  judge = {
    project_name    = try(tostring(local.cfg.judge.project_name), local.production.project_name)
    location        = try(tostring(local.cfg.judge.location), local.production.location)
    deployment_name = try(tostring(local.cfg.judge.deployment_name), null)
    model_name      = try(tostring(local.cfg.judge.model_name), try(tostring(local.cfg.judge.model), try(tostring(local.cfg.judge.deployment_name), null)))
    model_format    = try(tostring(local.cfg.judge.model_format), "OpenAI")
    model_version   = try(tostring(local.cfg.judge.model_version), null)
    sku             = try(tostring(local.cfg.judge.sku), "GlobalStandard")
    capacity        = try(tonumber(local.cfg.judge.capacity), 50)
  }

  foundry_account_list = concat(
    local.production.account_name != null ? [{ name = local.production.account_name, rg = local.production.account_rg }] : [],
    [for c in values(local.candidates) : { name = c.account_name, rg = c.account_rg } if c.is_foundry && c.account_name != null],
    local.judge_account_name != null ? [{ name = local.judge_account_name, rg = local.judge_account_rg }] : []
  )
  foundry_account_rgs  = { for a in local.foundry_account_list : a.name => a.rg... }
  foundry_account_refs = { for k, v in local.foundry_account_rgs : k => v[0] }

  # Existing accounts (looked up) + accounts created by foundry.tf. subdomain: https://<subdomain>.openai.azure.com/
  foundry_accounts = merge(
    {
      for k, a in data.azurerm_cognitive_account.foundry : k => {
        id        = a.id
        endpoint  = a.endpoint
        location  = a.location
        subdomain = try(regex("^https://([^./]+)\\.", a.endpoint)[0], k)
      }
    },
    {
      for k, a in azurerm_cognitive_account.foundry : k => {
        id        = a.id
        endpoint  = a.endpoint
        location  = a.location
        subdomain = a.custom_subdomain_name
      }
    }
  )

  candidate_foundry_account_names = distinct([for c in values(local.candidates) : c.account_name if c.is_foundry && c.account_name != null])
}
