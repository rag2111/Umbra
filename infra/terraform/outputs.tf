# No secret values are ever output. Subscription keys are read on demand with az rest (see subscription_key_instructions).

output "apim_gateway_url" {
  description = "APIM gateway URL."
  value       = module.apim.gateway_url
}

output "umbra_api_path" {
  description = "Path of the UMBRA API."
  value       = module.apim.api_path
}

output "umbra_api_base_url" {
  description = "Use this instead of your Azure OpenAI endpoint (same routes: /deployments/{deployment}/chat/completions?api-version=...)."
  value       = module.apim.api_base_url
}

output "subscription_key_instructions" {
  description = "Command that prints the primary key of the umbra-clients subscription (send it as the api-key header)."
  value       = "az rest --method post --url \"https://management.azure.com${module.apim.clients_subscription_id}/listSecrets?api-version=2022-08-01\" --query primaryKey -o tsv"
}

output "scoreboard_url" {
  description = "Static website hosting the latest published scoreboard."
  value       = module.scoreboard_hosting.web_endpoint
}

output "scoreboard_storage_account" {
  description = "Storage account of the scoreboard static website ($web container)."
  value       = module.scoreboard_hosting.storage_account_name
}

output "key_vault_name" {
  description = "Key Vault holding provider keys (placeholders REPLACE_ME until registered)."
  value       = module.core.key_vault_name
}

output "key_vault_uri" {
  description = "Key Vault URI."
  value       = module.core.key_vault_uri
}

output "key_vault_secret_placeholders" {
  description = "Secrets to fill in: az keyvault secret set --vault-name <key_vault_name> --name <secret> --value <key>."
  value       = module.candidates.secret_names
}

output "event_hub_namespace" {
  description = "Event Hubs namespace (FQDN <namespace>.servicebus.windows.net)."
  value       = module.capture.namespace_name
}

output "event_hub_name" {
  description = "Event hub receiving the captured production calls."
  value       = module.capture.eventhub_name
}

output "event_hub_consumer_groups" {
  description = "Consumer groups: dispatcher (Shadow Dispatcher) and evaluator (live collection)."
  value = {
    dispatcher = module.capture.dispatcher_consumer_group
    evaluator  = module.capture.evaluator_consumer_group
  }
}

output "results_storage_account" {
  description = "Results storage account."
  value       = module.core.results_storage_account_name
}

output "results_container" {
  description = "Container with dispatcher capture records (umbra-capture/v1 JSONL)."
  value       = module.core.captures_container_name
}

output "results_store" {
  description = "Where the dispatcher writes results: blob | cosmos | table."
  value       = local.capture.results_store
}

output "cosmos_endpoint" {
  description = "Cosmos DB endpoint (results_store = cosmos, else null)."
  value       = module.capture.cosmos_endpoint
}

output "dispatcher_name" {
  description = "Function app or Container App Job running the Shadow Dispatcher."
  value       = module.dispatcher.name
}

output "dispatcher_hosting" {
  description = "function | containerapp_job."
  value       = module.dispatcher.hosting
}

output "dispatcher_publish_command" {
  description = "How to deploy the dispatcher code."
  value       = module.dispatcher.publish_command
}

output "dispatcher_identity_client_id" {
  description = "Client id of the dispatcher user-assigned identity."
  value       = module.dispatcher.client_id
}

output "resource_group_name" {
  description = "UMBRA resource group."
  value       = module.core.resource_group_name
}

output "application_insights_name" {
  description = "Application Insights receiving dispatcher telemetry (workbook UMBRA – Shadow traffic)."
  value       = module.core.application_insights_name
}

output "log_analytics_workspace_id" {
  description = "Log Analytics workspace id."
  value       = module.core.log_analytics_workspace_id
}

output "shadow_mode" {
  description = "eventhub | apim-fanout."
  value       = local.apim.shadow_mode
}

output "candidate_backends" {
  description = "APIM backend per enabled candidate: { backend_name, url, provider_type }."
  value       = module.candidates.backends
}

output "foundry_endpoints" {
  description = "Foundry accounts referenced by the config (existing or created by UMBRA): name -> endpoint."
  value       = { for k, a in local.foundry_accounts : k => a.endpoint }
}

output "foundry_created" {
  description = "Foundry resources created and owned by this deployment (removed by destroy): resource groups, accounts, projects, production / judge / candidate deployments."
  value = {
    resource_groups       = [for rg in azurerm_resource_group.foundry : rg.id]
    accounts              = [for a in azurerm_cognitive_account.foundry : a.id]
    projects              = [for p in azurerm_cognitive_account_project.foundry : p.id]
    production_deployment = one(azurerm_cognitive_deployment.production[*].id)
    judge_deployment      = one(azurerm_cognitive_deployment.judge[*].id)
    candidate_deployments = module.candidates.deployment_ids
  }
}

output "created_by_umbra" {
  description = "Every resource id created by this deployment. Pre-existing APIM / Foundry resources are never in this list."
  value = concat(
    [for rg in azurerm_resource_group.foundry : rg.id],
    [for a in azurerm_cognitive_account.foundry : a.id],
    [for p in azurerm_cognitive_account_project.foundry : p.id],
    azurerm_cognitive_deployment.production[*].id,
    azurerm_cognitive_deployment.judge[*].id,
    module.core.created_ids,
    module.capture.created_ids,
    module.apim.created_ids,
    module.production_backend.created_ids,
    module.candidates.created_ids,
    module.dispatcher.created_ids,
    module.scoreboard_hosting.created_ids,
    module.rbac.created_ids,
    module.observability.created_ids
  )
}
