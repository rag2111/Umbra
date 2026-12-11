output "ready" {
  description = "Changes once every role assignment exists; consumed by other modules as an ordering marker."
  value = join(",", concat(
    [for k in sort(keys(azurerm_role_assignment.this)) : azurerm_role_assignment.this[k].id],
    [for k in sort(keys(azurerm_cosmosdb_sql_role_assignment.this)) : azurerm_cosmosdb_sql_role_assignment.this[k].id]
  ))
}

output "role_assignments" {
  description = "Role assignments made by UMBRA: key -> { role, scope }."
  value       = { for k, a in local.assignments : k => { role = a.role, scope = a.scope } }
}

output "created_ids" {
  description = "Resource ids created by this module."
  value = concat(
    [for a in azurerm_role_assignment.this : a.id],
    [for a in azurerm_cosmosdb_sql_role_assignment.this : a.id]
  )
}
