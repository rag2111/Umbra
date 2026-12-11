#!/usr/bin/env bash
# umbra check provider - readiness of a non-Foundry provider: Azure resource provider / feature registration
# (Fireworks on Foundry), Marketplace terms, API key in Key Vault, endpoint reachability and auth validity.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh check provider --provider fireworks|baseten|selfhosted [--vault <name>] [--config <file>] [--output table|json]

  fireworks   Microsoft.CognitiveServices registration, subscription feature Fireworks.EnableDeploy (needed for
              Fireworks models on Foundry, hosting: foundry) and every feature containing "Fireworks"
  all         Marketplace terms (az term show) when a candidate has marketplace: { publisher, offer, plan },
              otherwise "N/A (no Marketplace offer configured)"; API key present in Key Vault (secret from
              api_key_secret / auth.secret; WARN when it still holds REPLACE_ME); endpoint reachability and auth:
              az rest --skip-authorization-header GET <base_url>/models (the key is read from Key Vault, sent
              through a temporary 600 headers file and never printed)
Key Vault resolution: --vault, env UMBRA_KEYVAULT_NAME, .umbra/outputs.json (Terraform), vault tagged umbra.
Without a vault the key is taken from FIREWORKS_API_KEY / BASETEN_API_KEY / SELFHOSTED_API_KEY.

Flags
  --provider <name>   fireworks | baseten | selfhosted (required)
  --vault <name>      Key Vault holding the provider API keys
  --config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>      table | json
  --no-color          Disable colours
  --help              This help

Exit codes: 0 OK, 1 blocking problem, 2 az missing or not signed in
EOF
}

main() {
  local provider="" vault=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --provider) need_value "$@"; provider=${2,,}; shift 2 ;;
      --vault) need_value "$@"; vault=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  case "$provider" in fireworks|baseten|selfhosted) ;; "") die_usage "--provider is required" ;; *) die_usage "unsupported provider '$provider' (fireworks | baseten | selfhosted)" ;; esac
  umbra_setup "check provider"
  cfg_load
  section "Provider $provider"
  require_az

  local -a direct=() hosted=()
  local i n
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    [[ "$(cand_get "$i" type)" == "$provider" ]] || continue
    if cand_is_foundry "$i"; then hosted+=("$i"); else direct+=("$i"); fi
  done
  if (( ${#direct[@]} + ${#hosted[@]} == 0 )); then
    info provider "candidates" "no $provider candidate in the configuration"
  else
    info provider "candidates" "${#direct[@]} direct, ${#hosted[@]} on Foundry"
  fi

  # Azure resource provider / feature ---------------------------------------------------------------------------
  if [[ "$provider" == "fireworks" ]]; then
    local need=${#hosted[@]} st
    if az_run provider show -n Microsoft.CognitiveServices --query registrationState -o tsv; then
      st=${AZ_OUT%$'\n'}
      if [[ "$st" == "Registered" ]]; then pass provider "azure provider" "Microsoft.CognitiveServices Registered"
      elif (( need )); then fail provider "azure provider" "Microsoft.CognitiveServices $st - run: ./umbra.sh provider register --provider fireworks"
      else warn provider "azure provider" "Microsoft.CognitiveServices $st"; fi
    else
      warn provider "azure provider" "could not read Microsoft.CognitiveServices: $(az_err_summary)"
    fi
    if az_run feature show --namespace Microsoft.CognitiveServices --name Fireworks.EnableDeploy --query properties.state -o tsv; then
      st=${AZ_OUT%$'\n'}
    else
      st="NotRegistered"
    fi
    case "$st" in
      Registered) pass provider "feature Fireworks.EnableDeploy" "Registered" ;;
      Registering|Pending)
        if (( need )); then warn provider "feature Fireworks.EnableDeploy" "$st - run: ./umbra.sh provider register --provider fireworks --wait"
        else info provider "feature Fireworks.EnableDeploy" "$st (only needed for Fireworks models on Foundry)"; fi ;;
      *)
        if (( need )); then fail provider "feature Fireworks.EnableDeploy" "$st - required for Fireworks models on Foundry (hosting: foundry): ./umbra.sh provider register --provider fireworks --wait"
        else info provider "feature Fireworks.EnableDeploy" "$st (only needed for Fireworks models on Foundry, hosting: foundry)"; fi ;;
    esac
    add_table "Fireworks features (Microsoft.CognitiveServices)" "Feature" "State"
    if az_run feature list --namespace Microsoft.CognitiveServices --query "[?contains(name, 'Fireworks')].[name, properties.state]" -o tsv; then
      local line
      az_lines
      for line in "${AZ_LINES[@]}"; do [[ -z "$line" ]] && continue; split_tsv "$line"; add_row "${F[0]}" "${F[1]:-}"; done
    fi
  else
    info provider "azure provider" "N/A (no Azure resource provider for $provider)"
  fi

  # Marketplace -----------------------------------------------------------------------------------------------------
  local any_mp=0 pub off plan id
  for i in "${direct[@]}" "${hosted[@]}"; do
    pub=$(cand_get "$i" marketplace.publisher); off=$(cand_get "$i" marketplace.offer); plan=$(cand_get "$i" marketplace.plan)
    [[ -n "$pub" && -n "$off" && -n "$plan" ]] || continue
    any_mp=1; id=$(cand_get "$i" id)
    if az_run term show --publisher "$pub" --product "$off" --plan "$plan" --query accepted -o tsv; then
      if [[ "${AZ_OUT,,}" == true* ]]; then pass provider "marketplace $id" "terms accepted for $pub/$off/$plan"
      else fail provider "marketplace $id" "terms not accepted for $pub/$off/$plan - run: ./umbra.sh provider register --provider $provider"; fi
    else
      fail provider "marketplace $id" "could not read Marketplace terms for $pub/$off/$plan: $(az_err_summary)"
    fi
  done
  (( any_mp )) || info provider "marketplace" "N/A (no Marketplace offer configured)"

  # Key Vault + endpoint ----------------------------------------------------------------------------------------------
  for i in "${hosted[@]}"; do
    info provider "endpoint $(cand_get "$i" id)" "Fireworks on Foundry deployment $(cand_get "$i" deployment_name) - checked by: ./umbra.sh check foundry"
  done
  (( ${#direct[@]} == 0 )) && umbra_finish

  local envname have_vault=0
  envname=$(provider_key_env "$provider")
  if vault_resolve "$vault"; then
    have_vault=1
    info provider "key vault" "$UMBRA_VAULT (from $UMBRA_VAULT_SOURCE)"
  else
    warn provider "key vault" "UMBRA Key Vault not found (not deployed yet?) - pass --vault or set UMBRA_KEYVAULT_NAME; using \$$envname for the endpoint check"
  fi

  local secret key base header prefix authmode rc
  for i in "${direct[@]}"; do
    id=$(cand_get "$i" id)
    secret=$(cand_secret "$i"); header=$(cand_auth_header "$i"); prefix=$(cand_auth_prefix "$i")
    authmode=$(cand_get "$i" auth)
    [[ "$(cfg_kind "candidates.$i.auth")" == "map" ]] && authmode=""
    key=""
    if [[ "${header,,}" == "none" || "$authmode" == "none" ]]; then
      info provider "secret $id" "no authentication configured (auth: none)"
      header=none
    elif [[ -z "$secret" ]]; then
      warn provider "secret $id" "no api_key_secret / auth.secret configured"
    elif (( have_vault )); then
      kv_secret_get "$UMBRA_VAULT" "$secret"; rc=$?
      case $rc in
        0)
          if is_placeholder_secret "$UMBRA_SECRET"; then
            warn provider "secret $id" "secret $secret in $UMBRA_VAULT holds a placeholder (REPLACE_ME) - run: ./umbra.sh provider register --provider $provider"
          else
            pass provider "secret $id" "secret $secret present in $UMBRA_VAULT ($(mask_secret "$UMBRA_SECRET"))"
            key=$UMBRA_SECRET
          fi ;;
        1) fail provider "secret $id" "secret $secret not found in $UMBRA_VAULT - run: ./umbra.sh provider register --provider $provider" ;;
        *) warn provider "secret $id" "could not read secret $secret from $UMBRA_VAULT: $(az_err_summary)" ;;
      esac
    fi
    if [[ -z "$key" && "$header" != "none" && -n "${!envname:-}" ]]; then
      key=${!envname}
      info provider "secret $id" "using \$$envname from the environment for the endpoint check"
    fi
    base=$(cand_get "$i" base_url "$(provider_default_base_url "$provider")")
    base=${base%/}
    if [[ "$header" != "none" && -z "$key" ]]; then
      warn provider "endpoint $id" "skipped $base/models - no usable API key"
      continue
    fi
    local model
    model=$(cand_get "$i" model)
    if rest_external get "$base/models" "$header" "$prefix$key" --query "data[].id" -o tsv; then
      az_lines
      local cnt=0 l found=0
      for l in "${AZ_LINES[@]}"; do [[ -n "$l" ]] && ((cnt++)); [[ "$l" == "$model" ]] && found=1; done
      pass provider "endpoint $id" "$base reachable, authentication accepted, $cnt model(s) listed"
      if [[ -n "$model" && $cnt -gt 0 && $found -eq 0 ]]; then
        warn provider "model $id" "model '$model' is not in the /models list of $base (dedicated deployments may not be listed)"
      fi
    else
      case "$(az_http_status)" in
        401|403) fail provider "endpoint $id" "$base rejected the API key (HTTP $(az_http_status)) - update it: ./umbra.sh provider register --provider $provider" ;;
        404) warn provider "endpoint $id" "$base reachable but GET /models is not exposed (HTTP 404) - use: ./umbra.sh candidates test --id $id" ;;
        *) fail provider "endpoint $id" "$base unreachable: $(az_err_summary)" ;;
      esac
    fi
  done
  umbra_finish
}

main "$@"
