variable "config_path" {
  description = "Path to the single UMBRA configuration file (config/umbra.config.yaml). Everything else is derived from it."
  type        = string
  default     = "../../config/umbra.config.yaml"
}

variable "subscription_id" {
  description = "Azure subscription id. null = umbra.subscription_id from the config, else ARM_SUBSCRIPTION_ID / the az CLI default."
  type        = string
  default     = null
}

variable "dispatcher_package_path" {
  description = "Path to a pre-built Shadow Dispatcher zip (Flex Consumption, dependencies vendored in .python_packages). null = do not deploy code; the dispatcher_publish_command output tells you how to publish it."
  type        = string
  default     = null
}

variable "foundry_provision" {
  description = <<-EOT
    Foundry resources Terraform creates and owns, written by ./umbra.sh deploy (.umbra/foundry-provision.tfvars.json)
    after checking Azure and the Terraform state. Anything not listed must already exist and is only looked up.
    Keys: resource group name, account name, "<account>/<project>", "<account>/<deployment>".
    model_versions: "<account>/<deployment>" -> version resolved from the catalog (or Azure) when the config sets none.
  EOT
  type = object({
    resource_groups = optional(list(string), [])
    accounts        = optional(list(string), [])
    projects        = optional(list(string), [])
    deployments     = optional(list(string), [])
    model_versions  = optional(map(string), {})
  })
  default  = {}
  nullable = false
}

variable "key_vault_purge_protection_enabled" {
  description = "Enable purge protection on the UMBRA Key Vault. Off by default so `umbra destroy` can fully clean up a test environment."
  type        = bool
  default     = false
}
