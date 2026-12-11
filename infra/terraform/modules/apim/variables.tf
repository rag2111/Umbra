variable "mode" {
  description = "apim.mode: new = create the APIM service; existing = data lookup only (the service itself is never modified)."
  type        = string

  validation {
    condition     = contains(["new", "existing"], var.mode)
    error_message = "mode must be \"new\" or \"existing\"."
  }
}

variable "name" {
  description = "APIM service name."
  type        = string
}

variable "resource_group_name" {
  description = "Resource group of the APIM service."
  type        = string
}

variable "location" {
  description = "Region of a new APIM service."
  type        = string
}

variable "tags" {
  description = "Tags for a new APIM service."
  type        = map(string)
  default     = {}
}

variable "sku" {
  description = "SKU of a new APIM service: Developer | Basic | BasicV2 | Standard | StandardV2 | Premium | Consumption."
  type        = string
  default     = "Developer"
}

variable "sku_capacity" {
  description = "Units of a new APIM service (ignored for Consumption)."
  type        = number
  default     = 1
}

variable "publisher_email" {
  description = "Publisher e-mail of a new APIM service."
  type        = string
}

variable "publisher_name" {
  description = "Publisher name of a new APIM service."
  type        = string
}

variable "api_path" {
  description = "Path of the UMBRA API (the candidates API uses <api_path>-candidates)."
  type        = string
}

variable "shadow_enabled" {
  description = "Master switch for mirroring (named value umbra-shadow-enabled)."
  type        = bool
  default     = true
}

variable "shadow_mode" {
  description = "eventhub (log-to-eventhub -> Shadow Dispatcher) or apim-fanout (send-one-way-request per candidate)."
  type        = string
  default     = "eventhub"
}

variable "sampling_percent" {
  description = "Percentage of eligible production calls mirrored (0-100)."
  type        = number
  default     = 100
}

variable "include_operations" {
  description = "URL suffixes of the operations mirrored."
  type        = list(string)
  default     = ["chat/completions"]
}

variable "redact_pii" {
  description = "Mask e-mail, card, IBAN and phone patterns before capture."
  type        = bool
  default     = false
}

variable "max_body_chars" {
  description = "Request / response bodies are truncated to this many characters."
  type        = number
  default     = 60000
}

variable "production_type" {
  description = "production.type: foundry (APIM managed identity) or external (Key Vault backed key)."
  type        = string
  default     = "foundry"
}

variable "production_deployment" {
  description = "Production deployment name (named value umbra-production-deployment)."
  type        = string
}

variable "policies_dir" {
  description = "Directory holding the policy XML templates (infra/terraform/policies)."
  type        = string
}

variable "candidates" {
  description = "Normalised enabled candidates keyed by id (see root locals.tf)."
  type        = any
}

variable "eventhub_name" {
  description = "Event hub written by the logger umbra-capture-logger."
  type        = string
}

variable "eventhub_namespace_name" {
  description = "Event Hubs namespace name."
  type        = string
}

variable "eventhub_namespace_id" {
  description = "Event Hubs namespace id (shown in the APIM portal for the logger)."
  type        = string
}

variable "log_analytics_workspace_id" {
  description = "Log Analytics workspace for the diagnostic setting (mode new only)."
  type        = string
}

variable "dependency_ids" {
  description = "Ids of backends / named values created by other modules that the policies reference."
  type        = list(string)
  default     = []
}

variable "rbac_ready" {
  description = "Marker output of the rbac module: the APIM identity has its Event Hubs / Key Vault roles."
  type        = string
  default     = ""
}
