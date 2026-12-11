output "resource_group_name" {
  description = "UMBRA resource group name."
  value       = local.resource_group_name
}

output "resource_group_id" {
  description = "UMBRA resource group id."
  value       = local.resource_group_id
}

output "log_analytics_workspace_id" {
  description = "Log Analytics workspace resource id."
  value       = azurerm_log_analytics_workspace.this.id
}

output "application_insights_id" {
  description = "Application Insights resource id."
  value       = azurerm_application_insights.this.id
}

output "application_insights_name" {
  description = "Application Insights name."
  value       = azurerm_application_insights.this.name
}

output "application_insights_connection_string" {
  description = "Application Insights connection string (dispatcher telemetry)."
  value       = azurerm_application_insights.this.connection_string
  sensitive   = true
}

output "key_vault_id" {
  description = "Key Vault resource id."
  value       = azurerm_key_vault.this.id
}

output "key_vault_name" {
  description = "Key Vault name."
  value       = azurerm_key_vault.this.name
}

output "key_vault_uri" {
  description = "Key Vault URI."
  value       = azurerm_key_vault.this.vault_uri
}

output "results_storage_account_id" {
  description = "Results storage account id."
  value       = azurerm_storage_account.results.id
}

output "results_storage_account_name" {
  description = "Results storage account name."
  value       = azurerm_storage_account.results.name
}

output "results_blob_endpoint" {
  description = "Results storage blob endpoint (https://<account>.blob.core.windows.net/)."
  value       = azurerm_storage_account.results.primary_blob_endpoint
}

output "results_table_endpoint" {
  description = "Results storage table endpoint."
  value       = azurerm_storage_account.results.primary_table_endpoint
}

output "captures_container_name" {
  description = "Container receiving dispatcher capture records."
  value       = azurerm_storage_container.captures.name
}

output "results_container_name" {
  description = "Container for evaluator results."
  value       = azurerm_storage_container.results.name
}

output "created_ids" {
  description = "Resource ids created by this module."
  value = concat(
    azurerm_resource_group.this[*].id,
    [
      azurerm_log_analytics_workspace.this.id,
      azurerm_application_insights.this.id,
      azurerm_key_vault.this.id,
      azurerm_storage_account.results.id,
      azurerm_storage_container.captures.id,
      azurerm_storage_container.results.id,
    ]
  )
}
