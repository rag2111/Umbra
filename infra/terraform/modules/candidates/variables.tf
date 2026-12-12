variable "candidates" {
  description = "Normalised enabled candidates keyed by id (see root locals.tf): provider_type, is_foundry, account_name, model, deployment_name, base_url, secret_name, auth_mode, create (Terraform owns the deployment), model_format, model_name, model_version, sku, capacity."
  type        = any
}

variable "foundry_accounts" {
  description = "Foundry accounts referenced by the config (existing or created by UMBRA), keyed by account name: { id, endpoint, location, subdomain }."
  type        = any
  default     = {}
}

variable "key_vault_id" {
  description = "UMBRA Key Vault id (secret placeholders)."
  type        = string
}

variable "secret_names" {
  description = "Key Vault secret names to create as REPLACE_ME placeholders (candidate keys and the external production key)."
  type        = list(string)
  default     = []
}

variable "api_management_name" {
  description = "APIM service name."
  type        = string
}

variable "api_management_resource_group_name" {
  description = "Resource group of the APIM service."
  type        = string
}

variable "create_apim_named_values" {
  description = "Create Key Vault backed named values umbra-cand-<id>-key (apim-fanout mode: APIM authenticates to the candidates)."
  type        = bool
  default     = false
}

variable "rbac_ready" {
  description = "Marker output of the rbac module (deployer can write secrets, APIM can read them)."
  type        = string
  default     = ""
}

variable "foundry_projects_ready" {
  description = "IDs of the Foundry projects Terraform creates; deployments wait for them (an account accepts one operation at a time)."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags for Key Vault secrets."
  type        = map(string)
  default     = {}
}
