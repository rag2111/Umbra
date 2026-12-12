variable "type" {
  description = "production.type: foundry (existing account, managed identity) or external (OpenAI-compatible base_url + key)."
  type        = string
  default     = "foundry"

  validation {
    condition     = contains(["foundry", "external"], var.type)
    error_message = "production.type must be foundry or external."
  }
}

variable "account_name" {
  description = "Foundry / Azure OpenAI account name (type foundry)."
  type        = string
  default     = null
}

variable "account_id" {
  description = "Resource id of the Foundry account (type foundry)."
  type        = string
  default     = null
}

variable "account_endpoint" {
  description = "Endpoint of the Foundry account, e.g. https://<name>.cognitiveservices.azure.com/ (type foundry)."
  type        = string
  default     = null
}

variable "base_url" {
  description = "OpenAI-compatible base URL (type external)."
  type        = string
  default     = null
}

variable "api_key_secret_id" {
  description = "Versionless Key Vault secret id holding the external production key (type external)."
  type        = string
  default     = null
}

variable "api_management_name" {
  description = "APIM service name."
  type        = string
}

variable "api_management_resource_group_name" {
  description = "Resource group of the APIM service."
  type        = string
}

variable "rbac_ready" {
  description = "Marker output of the rbac module (APIM identity can read Key Vault secrets)."
  type        = string
  default     = ""
}
