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

variable "key_vault_purge_protection_enabled" {
  description = "Enable purge protection on the UMBRA Key Vault. Off by default so `umbra destroy` can fully clean up a test environment."
  type        = bool
  default     = false
}
