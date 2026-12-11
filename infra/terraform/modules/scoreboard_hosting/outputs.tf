output "storage_account_id" {
  description = "Scoreboard storage account id."
  value       = azurerm_storage_account.scoreboard.id
}

output "storage_account_name" {
  description = "Scoreboard storage account name."
  value       = azurerm_storage_account.scoreboard.name
}

output "web_endpoint" {
  description = "Static website URL of the scoreboard."
  value       = azurerm_storage_account.scoreboard.primary_web_endpoint
}

output "created_ids" {
  description = "Resource ids created by this module."
  value = [
    azurerm_storage_account.scoreboard.id,
    azurerm_storage_account_static_website.scoreboard.id,
    azurerm_storage_blob.index.id,
  ]
}
