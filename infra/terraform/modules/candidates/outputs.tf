output "backends" {
  description = "APIM backend per candidate: { backend_name, url, provider_type }."
  value = {
    for id, b in azurerm_api_management_backend.candidate : id => {
      backend_name  = b.name
      url           = b.url
      provider_type = var.candidates[id].provider_type
    }
  }
}

output "secret_versionless_ids" {
  description = "Versionless Key Vault secret ids by secret name (ids only, never values)."
  value       = { for name, s in azurerm_key_vault_secret.placeholder : name => s.versionless_id }
}

output "secret_names" {
  description = "Key Vault secret placeholders to fill in."
  value       = sort(keys(azurerm_key_vault_secret.placeholder))
}

output "deployment_ids" {
  description = "Foundry deployments created by UMBRA (missing at deploy time, candidate create: true), keyed by candidate id."
  value       = { for id, d in azurerm_cognitive_deployment.candidate : id => d.id }
}

output "created_ids" {
  description = "Resource ids created by this module."
  value = concat(
    [for s in azurerm_key_vault_secret.placeholder : s.resource_versionless_id],
    [for d in azurerm_cognitive_deployment.candidate : d.id],
    [for b in azurerm_api_management_backend.candidate : b.id],
    [for nv in azurerm_api_management_named_value.candidate_key : nv.id]
  )
}
