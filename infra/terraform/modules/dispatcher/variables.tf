variable "hosting" {
  description = "dispatcher.hosting: function (Flex Consumption, Event Hub trigger) | containerapp_job (event-driven KEDA job)."
  type        = string
  default     = "function"

  validation {
    condition     = contains(["function", "containerapp_job"], var.hosting)
    error_message = "hosting must be function or containerapp_job."
  }
}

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

variable "identity_name" {
  description = "User-assigned identity of the dispatcher."
  type        = string
}

variable "function_app_name" {
  description = "Function app name (hosting = function)."
  type        = string
}

variable "function_plan_name" {
  description = "Flex Consumption plan name (hosting = function)."
  type        = string
}

variable "function_storage_name" {
  description = "Function host / deployment storage account (hosting = function)."
  type        = string
}

variable "container_env_name" {
  description = "Container Apps environment name (hosting = containerapp_job)."
  type        = string
}

variable "container_job_name" {
  description = "Container App Job name (hosting = containerapp_job)."
  type        = string
}

variable "image" {
  description = "Dispatcher container image (hosting = containerapp_job)."
  type        = string
  default     = "ghcr.io/umbra-ai/umbra-dispatcher:latest"
}

variable "package_path" {
  description = "Pre-built function zip; null = publish separately (see output publish_command)."
  type        = string
  default     = null
}

variable "shadow_mode" {
  description = "apim.shadow.mode, exported as UMBRA_SHADOW_MODE. In apim-fanout mode APIM already calls the candidates, so the dispatcher must only persist records (never fan out again)."
  type        = string
  default     = "eventhub"
}

variable "config_b64" {
  description = "base64 of config/umbra.config.yaml (UMBRA_CONFIG_B64)."
  type        = string
}

variable "eventhub_namespace_name" {
  description = "Event Hubs namespace name (KEDA scaler)."
  type        = string
}

variable "eventhub_namespace_fqdn" {
  description = "<namespace>.servicebus.windows.net."
  type        = string
}

variable "eventhub_name" {
  description = "Capture hub name."
  type        = string
}

variable "consumer_group" {
  description = "Consumer group read by the dispatcher."
  type        = string
  default     = "dispatcher"
}

variable "results_store" {
  description = "blob | cosmos | table."
  type        = string
  default     = "blob"
}

variable "results_storage_account_id" {
  description = "Results storage account id (job checkpoint container)."
  type        = string
}

variable "results_storage_account_name" {
  description = "Results storage account name (KEDA checkpoint lookup)."
  type        = string
}

variable "results_account_url" {
  description = "Results blob endpoint."
  type        = string
}

variable "results_container" {
  description = "Container receiving capture records."
  type        = string
  default     = "captures"
}

variable "cosmos_endpoint" {
  description = "Cosmos DB endpoint (results_store = cosmos)."
  type        = string
  default     = null
}

variable "cosmos_database" {
  description = "Cosmos DB database."
  type        = string
  default     = "umbra"
}

variable "cosmos_container" {
  description = "Cosmos DB container."
  type        = string
  default     = "captures"
}

variable "table_endpoint" {
  description = "Table endpoint (results_store = table)."
  type        = string
  default     = null
}

variable "table_name" {
  description = "Table name (results_store = table)."
  type        = string
  default     = "umbracaptures"
}

variable "key_vault_uri" {
  description = "UMBRA Key Vault URI (provider keys)."
  type        = string
}

variable "foundry_endpoints_json" {
  description = "JSON map Foundry account name -> endpoint (UMBRA_FOUNDRY_ENDPOINTS)."
  type        = string
  default     = "{}"
}

variable "app_insights_connection_string" {
  description = "Application Insights connection string."
  type        = string
  sensitive   = true
}

variable "log_analytics_workspace_id" {
  description = "Log Analytics workspace (Container Apps environment logs)."
  type        = string
}
