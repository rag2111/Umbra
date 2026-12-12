#!/usr/bin/env bash
# umbra check foundry - Azure AI Foundry / Azure OpenAI account readiness and deployments vs configuration.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh check foundry [--name <account>] [--rg <resource-group>] [--config <file>] [--output table|json]

Checks a Foundry (AIServices) / Azure OpenAI account (default: production.foundry_account_name /
production.foundry_resource_group): exists, region, kind, endpoint, local auth disabled, public network access,
and every deployment (model name / version / format, SKU type, capacity in TPM x1000 or PTU, RAI policy).
Verifies the production deployment, the foundry / fireworks-foundry / baseten-foundry / custom-foundry candidates,
the judge and their projects on this account. With create: true (default) a missing account, project or deployment
of production, of a foundry / fireworks-foundry / baseten-foundry candidate or of the judge is reported as INFO
(./umbra.sh deploy creates it); missing deployments are checked against the region's model catalog (format,
version, SKU, retirement, capacity <= max, EU Data Boundary, DataZone) and, for Fireworks / Baseten models, the
subscription feature Fireworks.EnableDeploy / Baseten.EnableDeploy must be Registered. custom-foundry deployments,
the judge embeddings deployment and everything with create: false must exist.

Flags
  --name, -n <account>              Foundry / Azure OpenAI account name
  --rg, --resource-group, -g <rg>   Resource group of the account
  --config <file>                   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>                    table | json
  --no-color                        Disable colours
  --help                            This help

Example
  ./umbra.sh check foundry --name my-foundry --rg rg-ai-prod

Exit codes: 0 OK, 1 blocking problem, 2 az missing or not signed in
EOF
}

capacity_label() {  # capacity_label <sku> <capacity>
  local sku=$1 cap=$2
  [[ -z "$cap" || "$cap" == "null" ]] && { printf -- '-'; return; }
  if [[ "$sku" == *Provisioned* ]]; then printf "%s PTU" "$cap"
  elif is_int "${cap%%.*}"; then printf "%s (%s TPM)" "$cap" "$(( ${cap%%.*} * 1000 ))"
  else printf "%s" "$cap"; fi
}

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
  umbra_setup "check foundry"
  cfg_load
  [[ -z "$name" ]] && name=$(cfg_get production.foundry_account_name)
  [[ -z "$rg" ]] && rg=$(cfg_get production.foundry_resource_group)
  [[ -z "$name" || -z "$rg" ]] && die_usage "account name and resource group are required (--name/--rg or production.foundry_*)"
  section "Foundry account $name ($rg)"
  require_az

  # Foundry targets on this account (production + foundry / fireworks-foundry / baseten-foundry candidates)
  foundry_targets_load
  local -a tk=()
  local k
  for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
    [[ "$(lower "${T_ACCT[k]}")" == "${name,,}" && "$(lower "${T_RG[k]}")" == "${rg,,}" ]] && tk+=("$k")
  done

  if ! az_run cognitiveservices account show -n "$name" -g "$rg" --query "[location, kind, properties.endpoint, to_string(properties.disableLocalAuth), properties.publicNetworkAccess, properties.provisioningState, sku.name, properties.customSubDomainName, to_string(properties.allowProjectManagement)]" -o tsv; then
    if ! az_not_found; then
      fail foundry "exists" "could not read $name in $rg: $(az_err_summary)"
      umbra_finish
    fi
    local creatable=0 feat
    for k in "${tk[@]}"; do [[ "${T_CREATE[k]}" == true ]] && creatable=1; done
    if (( ! creatable )); then
      fail foundry "exists" "$name not found in $rg - create it, fix foundry_account_name / foundry_resource_group, or set create: true"
      umbra_finish
    fi
    info foundry "exists" "$name not found in $rg - ./umbra.sh deploy will create it (${T_LOC[${tk[0]}]}, kind AIServices) with its projects and deployments"
    for k in "${tk[@]}"; do
      if [[ "${T_CREATE[k]}" == true ]]; then
        feat=$(format_feature "${T_FMT[k]}")
        [[ -n "$feat" ]] && foundry_feature_check foundry "$feat" "${T_ROLE[k]} (${T_DEP[k]})"
        catalog_check foundry "${T_DEP[k]}" "${T_LOC[${tk[0]}]}" "${T_MODEL[k]}" "${T_FMT[k]}" "${T_VER[k]}" "${T_SKU[k]}" "${T_CAP[k]}"
      else
        fail foundry "deployment ${T_DEP[k]}" "${T_ROLE[k]}: create: false, but the account it needs does not exist"
      fi
    done
    umbra_finish
  fi
  az_lines
  local loc=${AZ_LINES[0]:-} kind=${AZ_LINES[1]:-} endpoint=${AZ_LINES[2]:-} dla=${AZ_LINES[3]:-} pna=${AZ_LINES[4]:-}
  local state=${AZ_LINES[5]:-} asku=${AZ_LINES[6]:-} sub=${AZ_LINES[7]:-} apm=$(lower "${AZ_LINES[8]:-}")
  pass foundry "exists" "$name in $rg ($loc), sku ${asku:-n/a}, provisioning state ${state:-unknown}"
  case "$kind" in
    AIServices|OpenAI) pass foundry "kind" "$kind" ;;
    *) warn foundry "kind" "kind ${kind:-unknown} - UMBRA expects AIServices (Foundry) or OpenAI" ;;
  esac
  info foundry "endpoint" "${endpoint:-n/a}${sub:+ (custom subdomain $sub)}"
  if [[ "${dla,,}" == "true" ]]; then
    pass foundry "local auth" "disabled - keyless access through managed identities (recommended)"
  else
    info foundry "local auth" "API keys enabled - UMBRA uses managed identities; consider disableLocalAuth: true"
  fi
  if [[ "${pna:-Enabled}" == "Disabled" ]]; then
    warn foundry "public network" "publicNetworkAccess Disabled - APIM and the Shadow Dispatcher need private endpoint connectivity"
  else
    pass foundry "public network" "publicNetworkAccess ${pna:-Enabled}"
  fi

  # deployments ------------------------------------------------------------------------------------------------
  local -A dep_model=() dep_ver=() dep_fmt=() dep_sku=() dep_cap=() dep_state=()
  local line
  add_table "Deployments in $name" "Deployment" "Model" "Version" "Format" "SKU" "Capacity" "RAI policy" "State"
  if az_run cognitiveservices account deployment list -n "$name" -g "$rg" --query "[].[name, properties.model.name, properties.model.version, properties.model.format, sku.name, to_string(sku.capacity), properties.raiPolicyName, properties.provisioningState]" -o tsv; then
    az_lines
    for line in "${AZ_LINES[@]}"; do
      [[ -z "$line" ]] && continue
      split_tsv "$line"
      local d=${F[0]}
      dep_model[$d]=${F[1]:-}; dep_ver[$d]=${F[2]:-}; dep_fmt[$d]=${F[3]:-}; dep_sku[$d]=${F[4]:-}
      dep_cap[$d]=$(fmt_num "${F[5]:-}"); dep_state[$d]=${F[7]:-}
      add_row "$d" "${F[1]:-}" "${F[2]:-}" "${F[3]:-}" "${F[4]:-}" "$(capacity_label "${F[4]:-}" "${dep_cap[$d]}")" "${F[6]:-}" "${F[7]:-}"
    done
    info foundry "deployments" "${#dep_model[@]} deployment(s) on $name"
  else
    fail foundry "deployments" "could not list deployments: $(az_err_summary)"
    umbra_finish
  fi

  # projects ---------------------------------------------------------------------------------------------------
  local -a seen_proj=()
  local proj
  for k in "${tk[@]}"; do
    proj=${T_PROJ[k]}
    [[ -z "$proj" ]] && continue
    in_list "$proj" "${seen_proj[@]}" && continue
    seen_proj+=("$proj")
    if az_run resource show -g "$rg" --namespace Microsoft.CognitiveServices --parent "accounts/$name" --resource-type projects -n "$proj" --query id -o tsv; then
      pass foundry "project $proj" "exists on $name"
    elif ! az_not_found; then
      fail foundry "project $proj" "could not read: $(az_err_summary)"
    elif ! _fp_create_allowed T_PROJ "$proj" "${T_ACCT[k]}"; then
      fail foundry "project $proj" "not found on $name and create: false - create it or remove project_name"
    elif [[ "$apm" != "true" ]]; then
      fail foundry "project $proj" "missing and $name does not allow projects (allowProjectManagement false) - enable it or remove project_name"
    else
      info foundry "project $proj" "not found on $name - ./umbra.sh deploy will create it"
    fi
  done

  # expected deployments ---------------------------------------------------------------------------------------
  local -a e_role=() e_dep=() e_model=() e_create=() e_fmt=() e_ver=() e_sku=() e_cap=()
  _expect() { e_role+=("$1"); e_dep+=("$2"); e_model+=("$3"); e_create+=("$4"); e_fmt+=("$5"); e_ver+=("$6"); e_sku+=("$7"); e_cap+=("$8"); }
  for k in "${tk[@]}"; do
    _expect "${T_ROLE[k]}" "${T_DEP[k]}" "${T_MODEL[k]}" "${T_CREATE[k]}" "${T_FMT[k]}" "${T_VER[k]}" "${T_SKU[k]}" "${T_CAP[k]}"
  done
  local i n
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    [[ "$(cand_get "$i" type)" == "custom-foundry" ]] && cand_is_foundry "$i" || continue
    [[ "$(lower "$(cand_account "$i")")" == "${name,,}" ]] || continue
    _expect "candidate $(cand_get "$i" id) (custom-foundry)" "$(cand_get "$i" deployment_name)" "$(cand_get "$i" model_name)" false "" "" "" ""
  done
  if [[ "$(cfg_get judge.type)" == "foundry" && "$(lower "$(judge_account)")" == "${name,,}" ]]; then
    [[ -n "$(cfg_get judge.embeddings_deployment)" ]] && _expect "judge embeddings" "$(cfg_get judge.embeddings_deployment)" "" false "" "" "" ""
  fi

  if (( ${#e_dep[@]} == 0 )); then
    info foundry "configuration" "no configured deployment uses $name"
  fi
  local k dep role
  for ((k = 0; k < ${#e_dep[@]}; k++)); do
    dep=${e_dep[k]}; role=${e_role[k]}
    if [[ -n "${dep_model[$dep]+x}" ]]; then
      local detail="$role: $dep -> ${dep_model[$dep]} ${dep_ver[$dep]} (${dep_fmt[$dep]}) ${dep_sku[$dep]} $(capacity_label "${dep_sku[$dep]}" "${dep_cap[$dep]}")"
      if [[ -n "${dep_state[$dep]}" && "${dep_state[$dep]}" != "Succeeded" ]]; then
        warn foundry "deployment $dep" "$detail - provisioning state ${dep_state[$dep]}"
      elif [[ -n "${e_model[k]}" && "${e_model[k],,}" != "${dep_model[$dep],,}" ]]; then
        warn foundry "deployment $dep" "$detail - config says model '${e_model[k]}' (reports and pricing use the config value)"
      else
        pass foundry "deployment $dep" "$detail"
      fi
    elif [[ "${e_create[k]}" == "true" ]]; then
      info foundry "deployment $dep" "$role: not deployed yet - ./umbra.sh deploy will create it (create: true)"
      local feat
      feat=$(format_feature "${e_fmt[k]}")
      [[ -n "$feat" ]] && foundry_feature_check foundry "$feat" "$role ($dep)"
      catalog_check foundry "$dep" "$loc" "${e_model[k]}" "${e_fmt[k]}" "${e_ver[k]}" "${e_sku[k]}" "${e_cap[k]}"
    elif [[ "$role" == *custom-foundry* || "$role" == judge* ]]; then
      fail foundry "deployment $dep" "$role: deployment not found on $name - UMBRA never creates it; deploy it first"
    else
      fail foundry "deployment $dep" "$role: deployment not found on $name and create: false - create it or set create: true"
    fi
  done
  umbra_finish
}

main "$@"
