variable "resource_group_name" {
  description = "UMBRA resource group."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "namespace_name" {
  description = "Event Hubs namespace name."
  type        = string
}

variable "sku" {
  description = "Event Hubs namespace SKU (Standard or Premium)."
  type        = string
  default     = "Standard"
}

variable "partitions" {
  description = "Partition count of the capture hub."
  type        = number
  default     = 4
}

variable "eventhub_name" {
  description = "Event hub receiving APIM log-to-eventhub records."
  type        = string
  default     = "umbra-requests"
}

variable "retention_days" {
  description = "capture.retention_days (Event Hubs keeps min(retention_days, 7) days)."
  type        = number
}

variable "sink" {
  description = "capture.sink: eventhub | storage (adds Event Hubs Capture to Avro) | appinsights (Event Hubs still deployed)."
  type        = string
  default     = "eventhub"
}

variable "results_store" {
  description = "capture.results_store: blob | cosmos | table."
  type        = string
  default     = "blob"
}

variable "results_storage_account_id" {
  description = "Results storage account id (Capture destination, Table results store)."
  type        = string
}

variable "cosmos_account_name" {
  description = "Cosmos DB account name (results_store = cosmos)."
  type        = string
}
