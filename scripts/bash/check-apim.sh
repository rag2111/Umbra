#!/usr/bin/env bash
# umbra check apim - API Management readiness: existence (or name availability for apim.mode new), SKU,
# capacity, region, platform version, VNet mode, gateway URL, managed identity, APIs, backends, loggers and
# UMBRA objects already present (idempotency).
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh check apim [--name <apim>] [--rg <resource-group>] [--config <file>] [--output table|json]

Checks the API Management service UMBRA uses (defaults: apim.name / apim.resource_group from the config):
exists (apim.mode new and missing -> INFO "will be created" + name availability), SKU / tier and capacity,
region, platform version (stv1 / stv2 / mtv1, v2 tiers), VNet mode (None / External / Internal), gateway URL,
system-assigned identity, existing APIs (az apim api list), backends and loggers (az rest, api-version
2024-05-01) and UMBRA objects that already exist.

Flags
  --name, -n <apim>                 APIM service name
  --rg, --resource-group, -g <rg>   Resource group of the APIM service
  --config <file>                   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>                    table | json
  --no-color                        Disable colours
  --help                            This help

Exit codes: 0 OK, 1 blocking problem, 2 az missing or not signed in
EOF
}

API_VERSION=2024-05-01

main() {
  local name="" rg=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--name) need_value "$@"; name=$2; shift 2 ;;
      -g|--rg|--resource-group) need_value "$@"; rg=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "check apim"
  cfg_load
  [[ -z "$name" ]] && name=$(cfg_get apim.name)
  [[ -z "$rg" ]] && rg=$(cfg_get apim.resource_group)
  [[ -z "$name" || -z "$rg" ]] && die_usage "APIM name and resource group are required (--name/--rg or apim.name/apim.resource_group)"
  local mode shadow_mode api_path cfg_sku
  mode=$(cfg_get apim.mode existing); shadow_mode=$(cfg_get apim.shadow.mode eventhub)
  api_path=$(cfg_get apim.api_path umbra/openai); cfg_sku=$(cfg_get apim.sku Developer)
  section "API Management $name ($rg)"
  require_az

  if ! az_run apim show -n "$name" -g "$rg" --query "[sku.name, to_string(sku.capacity), location, platformVersion, virtualNetworkType, gatewayUrl, identity.type, identity.principalId, provisioningState, publicNetworkAccess, id]" -o tsv; then
    if az_not_found; then
      if [[ "$mode" == "new" ]]; then
        info apim "exists" "$name not found in $rg - will be created by Terraform (apim.mode = new)"
        local body
        body="{\"name\": $(json_str "$name"), \"type\": \"Microsoft.ApiManagement/service\"}"
        if az_run rest --method post --url "https://management.azure.com/subscriptions/$AZ_SUB_ID/providers/Microsoft.ApiManagement/checkNameAvailability?api-version=$API_VERSION" --body "$body" --query "[to_string(nameAvailable), reason, message]" -o tsv; then
          az_lines
          if [[ "${AZ_LINES[0],,}" == "true" ]]; then
            pass apim "name availability" "$name is available (${name}.azure-api.net)"
          else
            fail apim "name availability" "$name is not available: ${AZ_LINES[1]:-} ${AZ_LINES[2]:-}"
          fi
        else
          warn apim "name availability" "could not check name availability: $(az_err_summary)"
        fi
        info apim "sku" "$cfg_sku x$(cfg_get apim.sku_capacity 1) will be created (v2 tiers deploy in minutes, classic tiers take 30-45 minutes)"
        if [[ "$cfg_sku" == "Consumption" && "$shadow_mode" == "eventhub" ]]; then
          warn apim "logger" "Consumption tier: verify Event Hubs logger (log-to-eventhub) support and throughput limits before using shadow.mode eventhub"
        fi
      else
        fail apim "exists" "$name not found in $rg - fix apim.name / apim.resource_group or set apim.mode: new"
      fi
    else
      fail apim "exists" "could not read $name in $rg: $(az_err_summary)"
    fi
    umbra_finish
  fi

  az_lines
  local sku=${AZ_LINES[0]:-} cap=${AZ_LINES[1]:-} loc=${AZ_LINES[2]:-} plat=${AZ_LINES[3]:-} vnet=${AZ_LINES[4]:-}
  local gw=${AZ_LINES[5]:-} idt=${AZ_LINES[6]:-} pid=${AZ_LINES[7]:-} state=${AZ_LINES[8]:-} pna=${AZ_LINES[9]:-} id=${AZ_LINES[10]:-}
  [[ "$cap" == "null" ]] && cap=""
  pass apim "exists" "$name in $rg ($loc), provisioning state ${state:-unknown}"
  if [[ "$mode" == "new" ]]; then
    info apim "mode" "apim.mode = new but $name already exists - fine when a previous umbra deploy created it, otherwise set apim.mode: existing"
  fi

  case "$sku" in
    Consumption)
      warn apim "sku" "Consumption (serverless): no capacity units; check Event Hubs logger and send-one-way-request support before relying on it" ;;
    Developer)
      pass apim "sku" "Developer x${cap:-1} (no SLA - fine for pilots, use Basic/Standard/Premium or a v2 tier in production)" ;;
    *) pass apim "sku" "$sku x${cap:-1}" ;;
  esac

  if [[ "$sku" == *V2 ]]; then
    pass apim "platform" "v2 tier ($sku) - platform managed by Azure"
  else
    case "${plat,,}" in
      stv2*|mtv1) pass apim "platform" "platform version $plat" ;;
      stv1) fail apim "platform" "platform version stv1 is retired - migrate the service to stv2 before adding UMBRA" ;;
      "") info apim "platform" "platform version not reported" ;;
      *) info apim "platform" "platform version $plat" ;;
    esac
  fi

  case "${vnet:-None}" in
    None) pass apim "network" "no VNet integration (virtualNetworkType None)" ;;
    External) pass apim "network" "External VNet mode - gateway is public, backends reachable through the VNet" ;;
    Internal) warn apim "network" "Internal VNet mode - the gateway is reachable only inside the VNet; Event Hubs and the Shadow Dispatcher must be reachable from it" ;;
    *) info apim "network" "virtualNetworkType $vnet" ;;
  esac
  if [[ "$pna" == "Disabled" ]]; then
    warn apim "public access" "publicNetworkAccess Disabled - clients, emulator and smoke tests must run inside the network"
  fi
  if [[ -n "$gw" ]]; then info apim "gateway" "$gw (UMBRA API: $gw/$api_path)"; else warn apim "gateway" "gateway URL not reported"; fi

  if [[ "$idt" == *SystemAssigned* ]]; then
    pass apim "identity" "system-assigned managed identity present (principal $pid)"
  else
    fail apim "identity" "no system-assigned managed identity (identity: ${idt:-None}) - required for keyless Foundry calls and Key Vault named values: az apim update -n $name -g $rg --set identity.type=SystemAssigned"
  fi

  # APIs -------------------------------------------------------------------------------------------------------
  local line umbra_api="" path_owner="" n_api=0
  add_table "APIs in $name" "Name" "Path" "Display name"
  if az_run apim api list --service-name "$name" -g "$rg" --query "[].[name, path, displayName]" -o tsv; then
    az_lines
    for line in "${AZ_LINES[@]}"; do
      [[ -z "$line" ]] && continue
      split_tsv "$line"
      add_row "${F[0]}" "${F[1]:-}" "${F[2]:-}"
      ((n_api++))
      [[ "${F[0]}" == umbra* ]] && umbra_api+="${umbra_api:+, }${F[0]}"
      [[ "${F[1]:-}" == "$api_path" ]] && path_owner=${F[0]}
    done
    if [[ -n "$path_owner" && "$path_owner" != umbra* ]]; then
      fail apim "api path" "path /$api_path is already used by API '$path_owner' - change apim.api_path"
    elif [[ -n "$path_owner" ]]; then
      info apim "api path" "/$api_path belongs to UMBRA API '$path_owner' (will be updated in place)"
    else
      pass apim "api path" "/$api_path is free ($n_api existing APIs)"
    fi
  else
    warn apim "apis" "could not list APIs: $(az_err_summary)"
  fi

  # backends ---------------------------------------------------------------------------------------------------
  local n_be=0 umbra_be=0
  add_table "Backends in $name" "Name" "URL"
  if az_run rest --method get --url "https://management.azure.com$id/backends?api-version=$API_VERSION" --query "value[].[name, properties.url]" -o tsv; then
    az_lines
    for line in "${AZ_LINES[@]}"; do
      [[ -z "$line" ]] && continue
      split_tsv "$line"
      add_row "${F[0]}" "${F[1]:-}"
      ((n_be++))
      [[ "${F[0]}" == umbra* ]] && ((umbra_be++))
    done
  else
    warn apim "backends" "could not list backends: $(az_err_summary)"
  fi

  # loggers ----------------------------------------------------------------------------------------------------
  local has_logger=0 n_eh=0
  add_table "Loggers in $name" "Name" "Type"
  if az_run rest --method get --url "https://management.azure.com$id/loggers?api-version=$API_VERSION" --query "value[].[name, properties.loggerType]" -o tsv; then
    az_lines
    for line in "${AZ_LINES[@]}"; do
      [[ -z "$line" ]] && continue
      split_tsv "$line"
      add_row "${F[0]}" "${F[1]:-}"
      [[ "${F[0]}" == "umbra-capture-logger" ]] && has_logger=1
      [[ "${F[1],,}" == "azureeventhub" ]] && ((n_eh++))
    done
    if (( has_logger )); then
      info apim "logger" "umbra-capture-logger exists (will be updated in place)"
    elif [[ "$shadow_mode" == "eventhub" || "$(cfg_get capture.sink eventhub)" == "eventhub" ]]; then
      pass apim "logger" "umbra-capture-logger (azureEventHub) will be created ($n_eh Event Hubs logger(s) already present)"
    fi
    if [[ "$sku" == "Consumption" ]]; then
      warn apim "logger" "Consumption tier: verify Event Hubs logger (log-to-eventhub) support and throughput limits before using shadow.mode eventhub"
    fi
  else
    warn apim "loggers" "could not list loggers: $(az_err_summary)"
  fi

  # UMBRA objects (idempotency) -----------------------------------------------------------------------------------
  local n_nv=0 n_fr=0
  if az_run rest --method get --url "https://management.azure.com$id/namedValues?api-version=$API_VERSION" --query "value[?starts_with(name, 'umbra-')].name" -o tsv; then
    az_lines; for line in "${AZ_LINES[@]}"; do [[ -n "$line" ]] && ((n_nv++)); done
  fi
  if az_run rest --method get --url "https://management.azure.com$id/policyFragments?api-version=$API_VERSION" --query "value[?starts_with(name, 'umbra-')].name" -o tsv; then
    az_lines; for line in "${AZ_LINES[@]}"; do [[ -n "$line" ]] && ((n_fr++)); done
  fi
  if [[ -z "$umbra_api" && $umbra_be -eq 0 && $has_logger -eq 0 && $n_nv -eq 0 && $n_fr -eq 0 ]]; then
    info apim "umbra objects" "none yet - fresh install"
  else
    info apim "umbra objects" "already present: APIs ${umbra_api:-none}, $umbra_be backend(s), logger $([[ $has_logger -eq 1 ]] && echo yes || echo no), $n_nv named value(s), $n_fr fragment(s) - deploy updates them in place"
  fi
  umbra_finish
}

main "$@"
