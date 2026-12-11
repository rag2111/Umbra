# =====================================================================================================================
#  APIM. mode = new      -> azurerm_api_management (system-assigned identity) + UMBRA objects
#        mode = existing -> data lookup ONLY + UMBRA objects. The service, its identity, SKU, network, diagnostics,
#                           other APIs and products are never modified, and no role is ever assigned on it.
#  UMBRA objects: named values umbra-*, policy fragments umbra-*, logger umbra-capture-logger, APIs umbra-api /
#                 umbra-candidates, product umbra, subscriptions umbra-clients / umbra-shadow.
# =====================================================================================================================

locals {
  is_new          = var.mode == "new"
  fanout          = var.shadow_mode == "apim-fanout"
  sku_name        = var.sku == "Consumption" ? "Consumption_0" : "${var.sku}_${var.sku_capacity}"
  candidates_path = "${var.api_path}-candidates"
}

resource "azurerm_api_management" "this" {
  count = local.is_new ? 1 : 0

  name                = var.name
  location            = var.location
  resource_group_name = var.resource_group_name
  publisher_name      = var.publisher_name
  publisher_email     = var.publisher_email
  sku_name            = local.sku_name
  tags                = var.tags

  identity {
    type = "SystemAssigned"
  }
}

data "azurerm_api_management" "existing" {
  count = local.is_new ? 0 : 1

  name                = var.name
  resource_group_name = var.resource_group_name

  lifecycle {
    postcondition {
      condition     = length(self.identity) > 0 && strcontains(self.identity[0].type, "SystemAssigned")
      error_message = "The existing APIM service has no system-assigned managed identity. UMBRA never modifies an existing APIM: enable it yourself (az apim update --name <apim> --resource-group <rg> --set identity.type=SystemAssigned) and run terraform again."
    }
  }
}

locals {
  apim_id      = one(concat(azurerm_api_management.this[*].id, data.azurerm_api_management.existing[*].id))
  apim_name    = one(concat(azurerm_api_management.this[*].name, data.azurerm_api_management.existing[*].name))
  gateway_url  = trimsuffix(one(concat(azurerm_api_management.this[*].gateway_url, data.azurerm_api_management.existing[*].gateway_url)), "/")
  principal_id = one(concat(azurerm_api_management.this[*].identity[0].principal_id, data.azurerm_api_management.existing[*].identity[0].principal_id))
}

# Ordering markers: values come from other modules (a module input cannot be used in depends_on directly).
resource "terraform_data" "rbac_ready" {
  input = var.rbac_ready
}

resource "terraform_data" "dependencies" {
  input = var.dependency_ids
}

# ---------------------------------------------------------------------------------------------------------------------
# Named values (referenced as {{name}} by the policies)
# ---------------------------------------------------------------------------------------------------------------------
locals {
  named_values = {
    "umbra-sampling-percent"      = tostring(var.sampling_percent)
    "umbra-shadow-enabled"        = var.shadow_enabled ? "true" : "false"
    "umbra-include-operations"    = join(",", var.include_operations)
    "umbra-redact-pii"            = var.redact_pii ? "true" : "false"
    "umbra-max-body-chars"        = tostring(floor(var.max_body_chars))
    "umbra-production-deployment" = var.production_deployment
    "umbra-gateway-url"           = local.gateway_url
  }
}

resource "azurerm_api_management_named_value" "settings" {
  for_each = local.named_values

  name                = each.key
  display_name        = each.key
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  value               = each.value
  secret              = false
  tags                = ["umbra"]
}

# apim-fanout: key of the umbra-shadow subscription, used by the self-calls to the umbra-candidates API.
# eventhub mode: the fragment never references it; a non-secret dummy keeps the named-value set identical.
resource "azurerm_api_management_named_value" "shadow_key" {
  name                = "umbra-shadow-subscription-key"
  display_name        = "umbra-shadow-subscription-key"
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  value               = local.fanout ? one(azurerm_api_management_subscription.shadow[*].primary_key) : "unused"
  secret              = local.fanout
  tags                = ["umbra"]
}

# ---------------------------------------------------------------------------------------------------------------------
# Logger -> Event Hubs with the APIM managed identity.
# endpoint_uri (<namespace>.servicebus.windows.net) without user_assigned_identity_client_id makes APIM authenticate
# with its SYSTEM-assigned identity, which holds "Azure Event Hubs Data Sender" on the hub (rbac module). No SAS key
# or connection string exists anywhere (the namespace has local authentication disabled).
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_api_management_logger" "capture" {
  name                = "umbra-capture-logger"
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  resource_id         = var.eventhub_namespace_id
  description         = "UMBRA capture: log-to-eventhub -> ${var.eventhub_name} (managed identity)"
  buffered            = true

  eventhub {
    name         = var.eventhub_name
    endpoint_uri = "${var.eventhub_namespace_name}.servicebus.windows.net"
  }

  depends_on = [terraform_data.rbac_ready]
}

# ---------------------------------------------------------------------------------------------------------------------
# Policy fragments (rawxml: the C# expressions contain raw quotes and < > which plain "xml" would reject)
# ---------------------------------------------------------------------------------------------------------------------
locals {
  candidate_call_template = file("${var.policies_dir}/umbra-candidate-call.xml")

  candidate_calls = local.fanout ? join("\n", [
    for id in sort(keys(var.candidates)) : replace(replace(replace(replace(replace(replace(replace(
      local.candidate_call_template,
      "__CANDIDATES_PATH__", local.candidates_path),
      "__CANDIDATE_ID__", id),
      "__PROVIDER_TYPE__", var.candidates[id].provider_type),
      "__MODEL__", var.candidates[id].model),
      "__TIMEOUT__", tostring(var.candidates[id].timeout_seconds)),
      "__OVERRIDES_B64__", var.candidates[id].overrides_b64),
      "__MIN_MAX_TOKENS__", tostring(var.candidates[id].min_max_tokens)
    )
  ]) : ""

  shadow_capture_xml = replace(file("${var.policies_dir}/fragment-umbra-shadow-capture.xml"), "__CANDIDATE_CALLS__", local.candidate_calls)
  capture_log_xml    = file("${var.policies_dir}/fragment-umbra-capture-log.xml")
  capture_error_xml  = file("${var.policies_dir}/fragment-umbra-capture-error.xml")
}

resource "azurerm_api_management_policy_fragment" "shadow_capture" {
  api_management_id = local.apim_id
  name              = "umbra-shadow-capture"
  description       = "UMBRA: sampling decision + provider-neutral copy of the request (inbound)"
  format            = "rawxml"
  value             = local.shadow_capture_xml

  depends_on = [
    azurerm_api_management_named_value.settings,
    azurerm_api_management_named_value.shadow_key,
  ]
}

resource "azurerm_api_management_policy_fragment" "capture_log" {
  api_management_id = local.apim_id
  name              = "umbra-capture-log"
  description       = "UMBRA: log-to-eventhub of sampled calls (outbound)"
  format            = "rawxml"
  value             = local.capture_log_xml

  depends_on = [
    azurerm_api_management_named_value.settings,
    azurerm_api_management_logger.capture,
  ]
}

resource "azurerm_api_management_policy_fragment" "capture_error" {
  api_management_id = local.apim_id
  name              = "umbra-capture-error"
  description       = "UMBRA: log-to-eventhub of failed sampled calls (on-error)"
  format            = "rawxml"
  value             = local.capture_error_xml

  depends_on = [
    azurerm_api_management_named_value.settings,
    azurerm_api_management_logger.capture,
  ]
}

# ---------------------------------------------------------------------------------------------------------------------
# UMBRA API: fronts the production deployment, Azure OpenAI compatible routes
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_api_management_api" "umbra" {
  name                  = "umbra-api"
  display_name          = "UMBRA API"
  description           = "Production LLM traffic with non-blocking shadow capture (UMBRA)."
  api_management_name   = local.apim_name
  resource_group_name   = var.resource_group_name
  revision              = "1"
  path                  = var.api_path
  protocols             = ["https"]
  api_type              = "http"
  subscription_required = true

  subscription_key_parameter_names {
    header = "api-key"
    query  = "api-key"
  }
}

locals {
  umbra_operations = {
    "deployment-chat-completions" = { display = "Chat completions (deployment route)", url = "/deployments/{deployment-id}/chat/completions" }
    "deployment-completions"      = { display = "Completions (deployment route)", url = "/deployments/{deployment-id}/completions" }
    "deployment-embeddings"       = { display = "Embeddings (deployment route)", url = "/deployments/{deployment-id}/embeddings" }
    "chat-completions"            = { display = "Chat completions (OpenAI v1 route, model in body)", url = "/chat/completions" }
  }
}

resource "azurerm_api_management_api_operation" "umbra" {
  for_each = local.umbra_operations

  operation_id        = each.key
  api_name            = azurerm_api_management_api.umbra.name
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  display_name        = each.value.display
  method              = "POST"
  url_template        = each.value.url

  dynamic "template_parameter" {
    for_each = strcontains(each.value.url, "{deployment-id}") ? ["deployment-id"] : []

    content {
      name     = template_parameter.value
      required = true
      type     = "string"
    }
  }
}

locals {
  # Leading XML comments are documentation for humans; the API policy document is sent from <policies> on.
  api_policy_template = replace(file("${var.policies_dir}/umbra-api-policy.xml"), "/^\\s*<!--[\\s\\S]*?-->\\s*/", "")
  api_policy_rendered = replace(local.api_policy_template, "__PRODUCTION_BACKEND_ID__", "umbra-production")

  # production.type = external: replace the managed-identity token with the Key Vault backed key (umbra-production-key).
  api_policy_xml = var.production_type == "external" ? replace(
    local.api_policy_rendered,
    "/<authentication-managed-identity[^>]*/>\\s*<set-header name=\"Authorization\" exists-action=\"override\">[\\s\\S]*?</set-header>/",
    "<set-header name=\"Authorization\" exists-action=\"override\">\n\t\t\t<value>Bearer {{umbra-production-key}}</value>\n\t\t</set-header>"
  ) : local.api_policy_rendered
}

resource "azurerm_api_management_api_policy" "umbra" {
  api_name            = azurerm_api_management_api.umbra.name
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  xml_content         = local.api_policy_xml

  depends_on = [
    azurerm_api_management_policy_fragment.shadow_capture,
    azurerm_api_management_policy_fragment.capture_log,
    azurerm_api_management_policy_fragment.capture_error,
    terraform_data.dependencies,
  ]
}

# Foundry production: the OpenAI v1 route (model in the body) lives under /openai/v1 on the account.
resource "azurerm_api_management_api_operation_policy" "chat_completions_v1" {
  count = var.production_type == "foundry" ? 1 : 0

  api_name            = azurerm_api_management_api.umbra.name
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  operation_id        = azurerm_api_management_api_operation.umbra["chat-completions"].operation_id
  xml_content         = <<-XML
    <policies>
      <inbound>
        <base />
        <rewrite-uri template="/v1/chat/completions" copy-unmatched-params="false" />
      </inbound>
      <backend>
        <base />
      </backend>
      <outbound>
        <base />
      </outbound>
      <on-error>
        <base />
      </on-error>
    </policies>
  XML

  depends_on = [azurerm_api_management_api_policy.umbra]
}

resource "azurerm_api_management_product" "umbra" {
  product_id            = "umbra"
  display_name          = "UMBRA"
  description           = "Client access to the UMBRA API."
  api_management_name   = local.apim_name
  resource_group_name   = var.resource_group_name
  subscription_required = true
  approval_required     = false
  published             = true
}

resource "azurerm_api_management_product_api" "umbra" {
  api_name            = azurerm_api_management_api.umbra.name
  product_id          = azurerm_api_management_product.umbra.product_id
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
}

resource "azurerm_api_management_subscription" "clients" {
  subscription_id     = "umbra-clients"
  display_name        = "UMBRA clients"
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  product_id          = azurerm_api_management_product.umbra.id
  state               = "active"
  allow_tracing       = false
}

# ---------------------------------------------------------------------------------------------------------------------
# apim-fanout only: umbra-candidates API (target of the send-one-way-request self-calls)
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_api_management_api" "candidates" {
  count = local.fanout ? 1 : 0

  name                  = "umbra-candidates"
  display_name          = "UMBRA candidates"
  description           = "Internal: shadow copies sent by umbra-shadow-capture (apim-fanout), routed to umbra-cand-<id>."
  api_management_name   = local.apim_name
  resource_group_name   = var.resource_group_name
  revision              = "1"
  path                  = local.candidates_path
  protocols             = ["https"]
  api_type              = "http"
  subscription_required = true

  subscription_key_parameter_names {
    header = "api-key"
    query  = "api-key"
  }
}

resource "azurerm_api_management_api_operation" "candidate_chat" {
  count = local.fanout ? 1 : 0

  operation_id        = "candidate-chat-completions"
  api_name            = azurerm_api_management_api.candidates[0].name
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  display_name        = "Candidate chat completions"
  method              = "POST"
  url_template        = "/{candidate-id}/chat/completions"

  template_parameter {
    name     = "candidate-id"
    required = true
    type     = "string"
  }
}

locals {
  auth_blocks = compact([
    for id in sort(keys(var.candidates)) : (
      var.candidates[id].auth_mode == "managed_identity" ? format(
        "\t\t\t<when condition=\"@(context.Variables.GetValueOrDefault<string>(\"umbraCandidateId\", \"\") == \"%s\")\">\n\t\t\t\t<authentication-managed-identity resource=\"https://cognitiveservices.azure.com\" />\n\t\t\t</when>",
        id
      ) :
      var.candidates[id].auth_mode == "header" ? format(
        "\t\t\t<when condition=\"@(context.Variables.GetValueOrDefault<string>(\"umbraCandidateId\", \"\") == \"%s\")\">\n\t\t\t\t<set-header name=\"%s\" exists-action=\"override\">\n\t\t\t\t\t<value>%s{{umbra-cand-%s-key}}</value>\n\t\t\t\t</set-header>\n\t\t\t</when>",
        id, var.candidates[id].auth_header, var.candidates[id].auth_prefix, id
      ) : ""
    )
  ])

  # <choose> needs at least one <when>: a no-op branch when every candidate is unauthenticated.
  auth_choose = length(local.auth_blocks) > 0 ? join("\n", local.auth_blocks) : "\t\t\t<when condition=\"@(false)\">\n\t\t\t\t<set-variable name=\"umbraNoAuth\" value=\"true\" />\n\t\t\t</when>"

  candidates_policy_template = replace(file("${var.policies_dir}/umbra-candidates-api-policy.xml"), "/^\\s*<!--[\\s\\S]*?-->\\s*/", "")
  candidates_policy_xml      = replace(local.candidates_policy_template, "__AUTH_CHOOSE__", local.auth_choose)
}

resource "azurerm_api_management_api_policy" "candidates" {
  count = local.fanout ? 1 : 0

  api_name            = azurerm_api_management_api.candidates[0].name
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  xml_content         = local.candidates_policy_xml

  depends_on = [
    azurerm_api_management_policy_fragment.capture_log,
    azurerm_api_management_policy_fragment.capture_error,
    terraform_data.dependencies,
  ]
}

# Scoped to the umbra-candidates API only: the key cannot call the production-facing UMBRA API.
resource "azurerm_api_management_subscription" "shadow" {
  count = local.fanout ? 1 : 0

  subscription_id     = "umbra-shadow"
  display_name        = "UMBRA shadow (internal self-calls)"
  api_management_name = local.apim_name
  resource_group_name = var.resource_group_name
  api_id              = "${local.apim_id}/apis/${azurerm_api_management_api.candidates[0].name}"
  state               = "active"
  allow_tracing       = false
}

# ---------------------------------------------------------------------------------------------------------------------
# Diagnostics -> Log Analytics (only for an APIM created by UMBRA; an existing service's diagnostics are untouched)
# ---------------------------------------------------------------------------------------------------------------------
resource "azurerm_monitor_diagnostic_setting" "apim" {
  count = local.is_new ? 1 : 0

  name                           = "umbra-apim-to-log-analytics"
  target_resource_id             = azurerm_api_management.this[0].id
  log_analytics_workspace_id     = var.log_analytics_workspace_id
  log_analytics_destination_type = "Dedicated"

  enabled_log {
    category_group = "allLogs"
  }
}
