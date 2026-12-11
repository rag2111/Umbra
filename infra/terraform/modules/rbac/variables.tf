variable "apim_principal_id" {
  description = "Object id of the APIM system-assigned identity."
  type        = string
}

variable "apim_cognitive_account_ids" {
  description = "Foundry accounts APIM calls with its identity (production + Foundry candidates), keyed by account name."
  type        = map(string)
  default     = {}
}

variable "dispatcher_principal_id" {
  description = "Object id of the dispatcher user-assigned identity."
  type        = string
}

variable "dispatcher_cognitive_account_ids" {
  description = "Foundry accounts the dispatcher calls (Foundry candidates + judge), keyed by account name."
  type        = map(string)
  default     = {}
}

variable "deployer_object_id" {
  description = "Object id of the identity running Terraform (operator: evaluator, secrets, scoreboard publish)."
  type        = string
}

variable "judge_account_ids" {
  description = "Judge Foundry account(s) the deployer / evaluator calls, keyed by account name."
  type        = map(string)
  default     = {}
}

variable "key_vault_id" {
  description = "UMBRA Key Vault id."
  type        = string
}

variable "eventhub_id" {
  description = "Capture hub id."
  type        = string
}

variable "results_storage_account_id" {
  description = "Results storage account id."
  type        = string
}

variable "scoreboard_storage_account_id" {
  description = "Scoreboard storage account id."
  type        = string
}

variable "results_store" {
  description = "blob | cosmos | table."
  type        = string
  default     = "blob"
}

variable "cosmos_account_id" {
  description = "Cosmos DB account id (results_store = cosmos)."
  type        = string
  default     = null
}

variable "cosmos_account_name" {
  description = "Cosmos DB account name (results_store = cosmos)."
  type        = string
  default     = null
}

variable "cosmos_resource_group_name" {
  description = "Resource group of the Cosmos DB account."
  type        = string
}
