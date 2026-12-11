output "workbook_id" {
  description = "Workbook resource id."
  value       = azurerm_application_insights_workbook.shadow_traffic.id
}

output "workbook_display_name" {
  description = "Workbook display name."
  value       = azurerm_application_insights_workbook.shadow_traffic.display_name
}

output "created_ids" {
  description = "Resource ids created by this module."
  value       = [azurerm_application_insights_workbook.shadow_traffic.id]
}
