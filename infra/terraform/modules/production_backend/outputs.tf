output "backend_name" {
  description = "APIM backend id used by the UMBRA API policy."
  value       = azurerm_api_management_backend.production.name
}

output "backend_url" {
  description = "Production backend URL."
  value       = azurerm_api_management_backend.production.url
}

output "account_id" {
  description = "Production account id (null for external)."
  value       = var.account_id
}

output "account_endpoint" {
  description = "Production account endpoint (null for external)."
  value       = var.account_endpoint
}

output "created_ids" {
  description = "Resource ids created by this module (never the Foundry account)."
  value = concat(
    [azurerm_api_management_backend.production.id],
    azurerm_api_management_named_value.production_key[*].id
  )
}
