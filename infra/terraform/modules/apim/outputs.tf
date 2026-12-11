output "api_management_id" {
  description = "APIM service id."
  value       = local.apim_id
}

output "api_management_name" {
  description = "APIM service name."
  value       = local.apim_name
}

output "resource_group_name" {
  description = "Resource group of the APIM service."
  value       = var.resource_group_name
}

output "gateway_url" {
  description = "APIM gateway URL (no trailing slash)."
  value       = local.gateway_url
}

output "principal_id" {
  description = "Object id of the APIM system-assigned managed identity."
  value       = local.principal_id
}

output "api_path" {
  description = "Path of the UMBRA API."
  value       = azurerm_api_management_api.umbra.path
}

output "api_base_url" {
  description = "Base URL clients use instead of their Azure OpenAI endpoint."
  value       = "${local.gateway_url}/${azurerm_api_management_api.umbra.path}"
}

output "candidates_api_path" {
  description = "Path of the umbra-candidates API (apim-fanout only, else null)."
  value       = one(azurerm_api_management_api.candidates[*].path)
}

output "clients_subscription_id" {
  description = "Resource id of the umbra-clients subscription (read the key with az rest .../listSecrets)."
  value       = azurerm_api_management_subscription.clients.id
}

output "shadow_subscription_id" {
  description = "Resource id of the umbra-shadow subscription (apim-fanout only, else null)."
  value       = one(azurerm_api_management_subscription.shadow[*].id)
}

output "logger_id" {
  description = "Id of the umbra-capture-logger logger."
  value       = azurerm_api_management_logger.capture.id
}

output "created_ids" {
  description = "Resource ids created by this module (never the existing APIM service)."
  value = concat(
    azurerm_api_management.this[*].id,
    [for nv in azurerm_api_management_named_value.settings : nv.id],
    [
      azurerm_api_management_named_value.shadow_key.id,
      azurerm_api_management_logger.capture.id,
      azurerm_api_management_policy_fragment.shadow_capture.id,
      azurerm_api_management_policy_fragment.capture_log.id,
      azurerm_api_management_policy_fragment.capture_error.id,
      azurerm_api_management_api.umbra.id,
      azurerm_api_management_api_policy.umbra.id,
      azurerm_api_management_product.umbra.id,
      azurerm_api_management_product_api.umbra.id,
      azurerm_api_management_subscription.clients.id,
    ],
    [for op in azurerm_api_management_api_operation.umbra : op.id],
    azurerm_api_management_api_operation_policy.chat_completions_v1[*].id,
    azurerm_api_management_api.candidates[*].id,
    azurerm_api_management_api_operation.candidate_chat[*].id,
    azurerm_api_management_api_policy.candidates[*].id,
    azurerm_api_management_subscription.shadow[*].id,
    azurerm_monitor_diagnostic_setting.apim[*].id
  )
}
