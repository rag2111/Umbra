#!/usr/bin/env bash
# umbra provider models - list the models a provider offers (and, for Fireworks / Baseten on Foundry, the region
# catalog and quota). Data the provider API does not expose (region, rate limits, quota) is reported as
# "N/A (not exposed by provider)" - never invented.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh provider models --provider fireworks|baseten [--region <region>] [--account-id <id>]
                                  [--filter <text>] [--vault <name>] [--config <file>] [--output table|json]

  fireworks   Serverless models: GET https://api.fireworks.ai/inference/v1/models; with an account id
              (--account-id, candidates[].account_id or FIREWORKS_ACCOUNT_ID) also
              GET https://api.fireworks.ai/v1/accounts/<id>/models and /deployments.
              Fireworks on Foundry (fireworks-foundry): az cognitiveservices model list -l <region> filtered on
              format Fireworks / name FW-* (version, SKUs, capacity default/max, retirement) and the matching
              quota lines of az cognitiveservices usage list.
  baseten     Model APIs: GET https://inference.baseten.co/v1/models (Authorization: Bearer <key>) and
              dedicated models: GET https://api.baseten.co/v1/models (Authorization: Api-Key <key>).
              Baseten does not expose serving regions through its API: reported as N/A, models still listed.
              Baseten on Foundry (baseten-foundry): region catalog filtered on format Baseten / name B10-* and quota.
All calls use az rest --skip-authorization-header. The API key comes from FIREWORKS_API_KEY / BASETEN_API_KEY
or from Key Vault (secret of the provider's first external candidate, default <provider>-api-key); never printed.

Flags
  --provider <name>         fireworks | baseten (required)
  --region, --location <r>  Region (Foundry catalog/quota; default umbra.location)
  --account-id <id>         Fireworks account id
  --filter <text>           Only models containing <text>
  --vault <name>            Key Vault holding the API key
  --config <file>           Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>            table | json
  --no-color                Disable colours
  --help                    This help

Example
  ./umbra.sh provider models --provider baseten --region northeurope

Exit codes: 0 OK, 1 a provider API call failed, 2 az missing / invalid usage
EOF
}

NA="N/A (not exposed by provider)"
matches() { [[ -z "$FILTER" || "${1,,}" == *"${FILTER,,}"* ]]; }

report_rest_error() {  # report_rest_error <check> <url>
  case "$(az_http_status)" in
    401|403) fail provider "$1" "$2 rejected the API key (HTTP $(az_http_status)) - update it: ./umbra.sh provider register --provider $PROVIDER" ;;
    *) fail provider "$1" "$2 failed: $(az_err_summary)" ;;
  esac
}

main() {
  local region="" account="" vault=""
  PROVIDER=""; FILTER=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --provider) need_value "$@"; PROVIDER=${2,,}; shift 2 ;;
      -l|--region|--location) need_value "$@"; region=${2,,}; shift 2 ;;
      --account-id) need_value "$@"; account=$2; shift 2 ;;
      --filter) need_value "$@"; FILTER=$2; shift 2 ;;
      --vault) need_value "$@"; vault=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  case "$PROVIDER" in fireworks|baseten) ;; "") die_usage "--provider is required" ;; *) die_usage "unsupported provider '$PROVIDER' (fireworks | baseten)" ;; esac
  umbra_setup "provider models"
  cfg_load
  local region_given=$region
  [[ -z "$region" ]] && region=$(cfg_get umbra.location)
  section "Models from $PROVIDER"
  require_az_cli
  az_try_login

  # API key: environment first, then Key Vault -------------------------------------------------------------------
  local envname key="" secret="" i n
  envname=$(provider_key_env "$PROVIDER")
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    if [[ "$(cand_provider "$i")" == "$PROVIDER" ]] && ! cand_is_provisioned "$i"; then
      [[ -z "$secret" ]] && secret=$(cand_secret "$i")
      [[ -z "$account" && "$PROVIDER" == "fireworks" ]] && account=$(cand_get "$i" account_id)
    fi
  done
  [[ -z "$secret" ]] && secret="$PROVIDER-api-key"
  [[ -z "$account" ]] && account=${FIREWORKS_ACCOUNT_ID:-}
  if [[ -n "${!envname:-}" ]]; then
    key=${!envname}
    info provider "api key" "from \$$envname"
  elif (( AZ_LOGGED_IN )) && vault_resolve "$vault"; then
    if kv_secret_get "$UMBRA_VAULT" "$secret" && ! is_placeholder_secret "$UMBRA_SECRET"; then
      key=$UMBRA_SECRET
      info provider "api key" "from Key Vault $UMBRA_VAULT secret $secret"
    else
      warn provider "api key" "secret $secret in $UMBRA_VAULT is missing or a placeholder - run: ./umbra.sh provider register --provider $PROVIDER"
    fi
  else
    warn provider "api key" "no API key: set \$$envname or deploy the UMBRA Key Vault (./umbra.sh provider register --provider $PROVIDER)"
  fi

  local line cnt
  if [[ "$PROVIDER" == "baseten" ]]; then
    if [[ -n "$region_given" ]]; then
      info provider "region" "$region_given: $NA - Baseten does not report serving regions through its API; models are listed regardless"
    else
      info provider "region" "$NA"
    fi
    info provider "rate limits / quota" "$NA"
    if [[ -n "$key" ]]; then
      local url=https://inference.baseten.co/v1/models
      add_table "Baseten Model APIs (inference.baseten.co)" "Model" "Owner" "Region"
      if rest_external get "$url" Authorization "Bearer $key" --query "data[].[id, owned_by]" -o tsv; then
        az_lines; cnt=0
        for line in "${AZ_LINES[@]}"; do
          [[ -z "$line" ]] && continue
          split_tsv "$line"; matches "${F[0]}" || continue
          add_row "${F[0]}" "${F[1]:-}" "N/A"; ((cnt++))
        done
        pass provider "model apis" "$cnt model(s) from $url"
      else
        report_rest_error "model apis" "$url"
      fi
      url=https://api.baseten.co/v1/models
      add_table "Baseten dedicated models (api.baseten.co)" "Model id" "Name" "Deployments" "Instance type" "Region"
      if rest_external get "$url" Authorization "Api-Key $key" --query "models[].[id, name, to_string(deployments_count), instance_type_name]" -o tsv; then
        az_lines; cnt=0
        for line in "${AZ_LINES[@]}"; do
          [[ -z "$line" ]] && continue
          split_tsv "$line"; matches "${F[0]} ${F[1]:-}" || continue
          add_row "${F[0]}" "${F[1]:-}" "$(fmt_num "${F[2]:-}")" "${F[3]:-}" "N/A"; ((cnt++))
        done
        pass provider "dedicated models" "$cnt model(s) from $url"
      else
        report_rest_error "dedicated models" "$url"
      fi
    fi
    foundry_catalog_and_quota "$region"
    umbra_finish
  fi

  # Fireworks ------------------------------------------------------------------------------------------------------
  info provider "region" "serverless: $NA"
  info provider "rate limits / quota" "serverless: $NA"
  if [[ -n "$key" ]]; then
    local url=https://api.fireworks.ai/inference/v1/models
    add_table "Fireworks serverless models (api.fireworks.ai)" "Model" "Owner" "Context length"
    if rest_external get "$url" Authorization "Bearer $key" --query "data[].[id, owned_by, to_string(context_length)]" -o tsv; then
      az_lines; cnt=0
      for line in "${AZ_LINES[@]}"; do
        [[ -z "$line" ]] && continue
        split_tsv "$line"; matches "${F[0]}" || continue
        add_row "${F[0]}" "${F[1]:-}" "${F[2]:-}"; ((cnt++))
      done
      pass provider "serverless models" "$cnt model(s) from $url"
    else
      report_rest_error "serverless models" "$url"
    fi
    if [[ -n "$account" ]]; then
      url="https://api.fireworks.ai/v1/accounts/$account/models"
      add_table "Fireworks account models ($account)" "Model" "Display name" "State" "Kind"
      if rest_external get "$url" Authorization "Bearer $key" --query "models[].[name, displayName, state, kind]" -o tsv; then
        az_lines; cnt=0
        for line in "${AZ_LINES[@]}"; do
          [[ -z "$line" ]] && continue
          split_tsv "$line"; matches "${F[0]}" || continue
          add_row "${F[0]}" "${F[1]:-}" "${F[2]:-}" "${F[3]:-}"; ((cnt++))
        done
        pass provider "account models" "$cnt model(s) in account $account"
      else
        report_rest_error "account models" "$url"
      fi
      url="https://api.fireworks.ai/v1/accounts/$account/deployments"
      add_table "Fireworks deployments ($account)" "Deployment" "Base model" "State" "Min replicas" "Max replicas"
      if rest_external get "$url" Authorization "Bearer $key" --query "deployments[].[name, baseModel, state, to_string(minReplicaCount), to_string(maxReplicaCount)]" -o tsv; then
        az_lines; cnt=0
        for line in "${AZ_LINES[@]}"; do
          [[ -z "$line" ]] && continue
          split_tsv "$line"; matches "${F[0]} ${F[1]:-}" || continue
          add_row "${F[0]}" "${F[1]:-}" "${F[2]:-}" "${F[3]:-}" "${F[4]:-}"; ((cnt++))
        done
        pass provider "deployments" "$cnt deployment(s) in account $account"
      else
        report_rest_error "deployments" "$url"
      fi
    else
      info provider "account models" "N/A (no Fireworks account id: --account-id, candidates[].account_id or FIREWORKS_ACCOUNT_ID)"
    fi
  fi

  foundry_catalog_and_quota "$region"
  umbra_finish
}

# Fireworks / Baseten on Foundry: region catalog (format Fireworks|Baseten, name FW-*|B10-*) + quota lines.
foundry_catalog_and_quota() {
  local region=$1 label fmt prefix line cnt
  label=$(provider_label "$PROVIDER"); fmt=${label,,}
  if [[ "$PROVIDER" == "fireworks" ]]; then prefix=FW-; else prefix=B10-; fi
  if (( ! AZ_LOGGED_IN )); then
    warn provider "foundry catalog" "not signed in to Azure (az login) - $label on Foundry catalog and quota skipped"
    return 0
  fi
  add_table "$label models on Foundry in $region" "Model" "Version" "Lifecycle" "SKU capacity (default/max)" "Retirement"
  if catalog_load "$region"; then
    local row j caps dep
    cnt=0
    for row in "${CATALOG_ROWS[@]}"; do
      split_tsv "$row"
      [[ "${F[0],,}" == "$fmt" || "${F[1]}" == "$prefix"* ]] || continue
      matches "${F[1]}" || continue
      local -a sk=() de=() mx=()
      IFS=, read -r -a sk <<< "${F[6]:-}"; IFS=, read -r -a de <<< "${F[7]:-}"; IFS=, read -r -a mx <<< "${F[8]:-}"
      caps=""
      for j in "${!sk[@]}"; do caps+="${caps:+; }${sk[j]} $(fmt_num "${de[j]:-}")/$(fmt_num "${mx[j]:-}")"; done
      dep=${F[5]:-}; [[ "$dep" == "null" ]] && dep=""
      add_row "${F[1]}" "${F[2]}" "${F[3]:-}" "$caps" "${dep:0:10}"
      ((cnt++))
    done
    if (( cnt > 0 )); then
      pass provider "foundry catalog" "$cnt $label model version(s) in the $region catalog"
    else
      info provider "foundry catalog" "no $label models in the $region catalog"
    fi
  else
    warn provider "foundry catalog" "could not list the model catalog in $region: $CATALOG_ERROR"
  fi
  add_table "$label quota on Foundry in $region" "Usage name" "Used" "Limit" "Free" "Unit"
  if az_run cognitiveservices usage list -l "$region" --query "[].[name.value, currentValue, limit, unit]" -o tsv; then
    az_lines; cnt=0
    local u l
    for line in "${AZ_LINES[@]}"; do
      [[ -z "$line" ]] && continue
      split_tsv "$line"
      [[ "${F[0],,}" == *"$fmt"* || "${F[0],,}" == *"${prefix,,}"* ]] || continue
      u=$(fmt_num "${F[1]:-0}"); l=$(fmt_num "${F[2]:-0}")
      add_row "${F[0]}" "$u" "$l" "$(num_calc "$l - $u")" "${F[3]:-}"; ((cnt++))
    done
    info provider "foundry quota" "$cnt $label quota line(s) in $region"
  else
    warn provider "foundry quota" "could not list quota in $region: $(az_err_summary)"
  fi
}

main "$@"
