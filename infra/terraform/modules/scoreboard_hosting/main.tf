# Static website hosting for the evaluator scoreboard (scoreboard.html is published as index.html by
# `umbra scoreboard publish`). Separate from the results account so the capture data is never web-exposed.
resource "azurerm_storage_account" "scoreboard" {
  name                            = var.storage_account_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  tags                            = var.tags
}

resource "azurerm_storage_account_static_website" "scoreboard" {
  storage_account_id = azurerm_storage_account.scoreboard.id
  index_document     = "index.html"
  error_404_document = "index.html"
}

resource "terraform_data" "rbac_ready" {
  input = var.rbac_ready
}

# Placeholder until the first evaluation is published; later uploads are not reverted by Terraform.
resource "azurerm_storage_blob" "index" {
  name                   = "index.html"
  storage_account_name   = azurerm_storage_account.scoreboard.name
  storage_container_name = "$web"
  type                   = "Block"
  content_type           = "text/html; charset=utf-8"
  source_content         = <<-HTML
    <!doctype html>
    <html lang="en">
    <head><meta charset="utf-8"><title>UMBRA scoreboard (${var.environment})</title></head>
    <body style="font-family:system-ui,sans-serif;max-width:720px;margin:4rem auto;line-height:1.5">
      <h1>UMBRA scoreboard</h1>
      <p>No evaluation has been published for environment <strong>${var.environment}</strong> yet.</p>
      <p>Run <code>./umbra.sh evaluate</code> and then <code>./umbra.sh scoreboard publish</code>.</p>
    </body>
    </html>
  HTML

  lifecycle {
    ignore_changes = [source_content, content_type, content_md5]
  }

  depends_on = [
    azurerm_storage_account_static_website.scoreboard,
    terraform_data.rbac_ready,
  ]
}
