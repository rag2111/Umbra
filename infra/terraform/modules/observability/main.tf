# Workbook over the dispatcher telemetry. The dispatcher records one dependency per candidate call with the custom
# dimensions umbra.candidate_id, umbra.status, umbra.latency_ms and umbra.correlation_id.
locals {
  umbra_calls = "dependencies\n| where isnotempty(tostring(customDimensions[\"umbra.candidate_id\"]))\n| extend candidate = tostring(customDimensions[\"umbra.candidate_id\"]), status = tostring(customDimensions[\"umbra.status\"]), latency_ms = todouble(customDimensions[\"umbra.latency_ms\"]), correlation_id = tostring(customDimensions[\"umbra.correlation_id\"])\n| extend latency_ms = iif(isnull(latency_ms), duration, latency_ms)"

  queries = {
    calls_by_candidate = {
      title         = "Dispatcher calls by candidate"
      visualization = "barchart"
      query         = "${local.umbra_calls}\n| summarize calls = count(), succeeded = countif(success == true) by candidate\n| order by calls desc"
    }
    latency_by_candidate = {
      title         = "Latency p50 / p95 by candidate (ms)"
      visualization = "table"
      query         = "${local.umbra_calls}\n| where success == true\n| summarize p50_ms = round(percentile(latency_ms, 50), 1), p95_ms = round(percentile(latency_ms, 95), 1), calls = count() by candidate\n| order by p95_ms asc"
    }
    errors_by_status = {
      title         = "Errors by candidate and status"
      visualization = "table"
      query         = "${local.umbra_calls}\n| where success == false or toint(status) >= 400\n| summarize errors = count() by candidate, status\n| order by errors desc"
    }
    sampled_volume = {
      title         = "Sampled production requests over time (distinct correlation ids)"
      visualization = "timechart"
      query         = "${local.umbra_calls}\n| summarize sampled_requests = dcount(correlation_id), candidate_calls = count() by bin(timestamp, 15m)\n| order by timestamp asc"
    }
  }

  query_order = ["sampled_volume", "calls_by_candidate", "latency_by_candidate", "errors_by_status"]

  workbook = {
    version = "Notebook/1.0"
    items = concat(
      [
        {
          type = 1
          name = "header"
          content = {
            json = "## UMBRA – Shadow traffic\nShadow calls made by the Shadow Dispatcher to every candidate model (Application Insights `dependencies`, custom dimensions `umbra.*`). Production traffic is never affected by anything shown here."
          }
        },
        {
          type = 9
          name = "parameters"
          content = {
            version = "KqlParameterItem/1.0"
            parameters = [
              {
                id         = "b4f6c1d2-6a59-4d2e-9f0e-2f6d3c1a7e01"
                version    = "KqlParameterItem/1.0"
                name       = "TimeRange"
                label      = "Time range"
                type       = 4
                isRequired = true
                value      = { durationMs = 86400000 }
                typeSettings = {
                  selectableValues = [
                    { durationMs = 3600000 },
                    { durationMs = 14400000 },
                    { durationMs = 86400000 },
                    { durationMs = 259200000 },
                    { durationMs = 604800000 },
                    { durationMs = 2592000000 },
                  ]
                  allowCustom = true
                }
              }
            ]
            style        = "pills"
            queryType    = 0
            resourceType = "microsoft.insights/components"
          }
        },
      ],
      [
        for k in local.query_order : {
          type = 3
          name = k
          content = {
            version                  = "KqlItem/1.0"
            title                    = local.queries[k].title
            query                    = local.queries[k].query
            size                     = 0
            timeContextFromParameter = "TimeRange"
            queryType                = 0
            resourceType             = "microsoft.insights/components"
            visualization            = local.queries[k].visualization
          }
        }
      ]
    )
    isLocked            = false
    fallbackResourceIds = [var.application_insights_id]
  }
}

resource "random_uuid" "workbook" {}

resource "azurerm_application_insights_workbook" "shadow_traffic" {
  name                = random_uuid.workbook.result
  resource_group_name = var.resource_group_name
  location            = var.location
  display_name        = var.display_name
  category            = "workbook"
  source_id           = lower(var.application_insights_id)
  data_json           = jsonencode(local.workbook)
  tags                = var.tags
}
