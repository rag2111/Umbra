variable "storage_account_name" {
  description = "Scoreboard storage account name (lowercase, no dashes, <= 24)."
  type        = string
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

variable "environment" {
  description = "umbra.environment (shown on the placeholder page)."
  type        = string
  default     = "dev"
}

variable "rbac_ready" {
  description = "Marker output of the rbac module (deployer holds Storage Blob Data Contributor on this account)."
  type        = string
  default     = ""
}
