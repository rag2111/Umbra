variable "create_resource_group" {
  description = "true = create the resource group; false = look it up (it must already exist)."
  type        = bool
}

variable "resource_group_name" {
  description = "Resource group for every UMBRA resource."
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

variable "tenant_id" {
  description = "Entra ID tenant id (Key Vault)."
  type        = string
}

variable "log_analytics_name" {
  description = "Log Analytics workspace name."
  type        = string
}

variable "app_insights_name" {
  description = "Application Insights name."
  type        = string
}

variable "key_vault_name" {
  description = "Key Vault name (<= 24 characters)."
  type        = string
}

variable "results_storage_name" {
  description = "Results storage account name (lowercase, no dashes, <= 24)."
  type        = string
}

variable "retention_days" {
  description = "capture.retention_days: blob lifecycle; Log Analytics keeps max(30, retention_days)."
  type        = number
}

variable "key_vault_purge_protection_enabled" {
  description = "Purge protection on the Key Vault."
  type        = bool
  default     = false
}

variable "results_shared_key_enabled" {
  description = "Allow shared-key access on the results account (only needed by Event Hubs Capture, capture.sink = storage)."
  type        = bool
  default     = false
}
