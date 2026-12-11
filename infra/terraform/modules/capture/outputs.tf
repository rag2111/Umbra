output "namespace_id" {
  description = "Event Hubs namespace id."
  value       = azurerm_eventhub_namespace.this.id
}

output "namespace_name" {
  description = "Event Hubs namespace name."
  value       = azurerm_eventhub_namespace.this.name
}

output "namespace_fqdn" {
  description = "Fully qualified namespace (<ns>.servicebus.windows.net)."
  value       = "${azurerm_eventhub_namespace.this.name}.servicebus.windows.net"
}

output "eventhub_id" {
  description = "Capture hub id (scope of the Event Hubs data roles)."
  value       = azurerm_eventhub.requests.id
}

output "eventhub_name" {
  description = "Capture hub name."
  value       = azurerm_eventhub.requests.name
}

output "dispatcher_consumer_group" {
  description = "Consumer group read by the Shadow Dispatcher."
  value       = azurerm_eventhub_consumer_group.dispatcher.name
}

output "evaluator_consumer_group" {
  description = "Consumer group read by the evaluators (live collection)."
  value       = azurerm_eventhub_consumer_group.evaluator.name
}

output "capture_container_name" {
  description = "Event Hubs Capture (Avro) container, null when capture.sink != storage."
  value       = one(azurerm_storage_container.eventhub_capture[*].name)
}

output "cosmos_account_id" {
  description = "Cosmos DB account id (null unless results_store = cosmos)."
  value       = one(azurerm_cosmosdb_account.this[*].id)
}

output "cosmos_account_name" {
  description = "Cosmos DB account name (null unless results_store = cosmos)."
  value       = one(azurerm_cosmosdb_account.this[*].name)
}

output "cosmos_endpoint" {
  description = "Cosmos DB endpoint (null unless results_store = cosmos)."
  value       = one(azurerm_cosmosdb_account.this[*].endpoint)
}

output "cosmos_database_name" {
  description = "Cosmos DB database name."
  value       = "umbra"
}

output "cosmos_container_name" {
  description = "Cosmos DB container name."
  value       = "captures"
}

output "table_name" {
  description = "Table results store name."
  value       = "umbracaptures"
}

output "created_ids" {
  description = "Resource ids created by this module."
  value = concat(
    [
      azurerm_eventhub_namespace.this.id,
      azurerm_eventhub.requests.id,
      azurerm_eventhub_consumer_group.dispatcher.id,
      azurerm_eventhub_consumer_group.evaluator.id,
    ],
    azurerm_storage_container.eventhub_capture[*].id,
    azurerm_cosmosdb_account.this[*].id,
    azurerm_cosmosdb_sql_database.umbra[*].id,
    azurerm_cosmosdb_sql_container.captures[*].id,
    azapi_resource.captures_table[*].id
  )
}
