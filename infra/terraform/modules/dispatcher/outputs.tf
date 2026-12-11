output "name" {
  description = "Function app or Container App Job name."
  value       = local.is_function ? var.function_app_name : var.container_job_name
}

output "hosting" {
  description = "function | containerapp_job."
  value       = var.hosting
}

output "resource_id" {
  description = "Function app or Container App Job id."
  value       = one(concat(azurerm_function_app_flex_consumption.dispatcher[*].id, azurerm_container_app_job.dispatcher[*].id))
}

output "principal_id" {
  description = "Object id of the dispatcher user-assigned identity."
  value       = azurerm_user_assigned_identity.dispatcher.principal_id
}

output "client_id" {
  description = "Client id of the dispatcher user-assigned identity (AZURE_CLIENT_ID)."
  value       = azurerm_user_assigned_identity.dispatcher.client_id
}

output "identity_id" {
  description = "Resource id of the dispatcher user-assigned identity."
  value       = azurerm_user_assigned_identity.dispatcher.id
}

output "function_storage_account_id" {
  description = "Function host storage account id (null for containerapp_job)."
  value       = one(azurerm_storage_account.function[*].id)
}

output "publish_command" {
  description = "How to (re)deploy the dispatcher code."
  value = (
    local.is_job ? "az containerapp job update --name ${var.container_job_name} --resource-group ${var.resource_group_name} --image <registry>/umbra-dispatcher:<tag>   (current image: ${var.image})" :
    var.package_path == null ? "cd dispatcher/python && func azure functionapp publish ${var.function_app_name} --python" :
    "Deployed by Terraform from ${var.package_path} (zip deploy). Re-run terraform apply after rebuilding the package, or: cd dispatcher/python && func azure functionapp publish ${var.function_app_name} --python"
  )
}

output "created_ids" {
  description = "Resource ids created by this module."
  value = concat(
    [azurerm_user_assigned_identity.dispatcher.id],
    azurerm_storage_account.function[*].id,
    azurerm_storage_container.deployment[*].id,
    azurerm_role_assignment.function_storage[*].id,
    azurerm_service_plan.flex[*].id,
    azurerm_function_app_flex_consumption.dispatcher[*].id,
    azurerm_storage_container.checkpoints[*].id,
    azurerm_container_app_environment.dispatcher[*].id,
    azurerm_container_app_job.dispatcher[*].id
  )
}
