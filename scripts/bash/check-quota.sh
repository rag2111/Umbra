#!/usr/bin/env bash
# umbra check quota - Azure AI Foundry quota per usage pool and model catalog of a region, with requested
# capacity (candidates with create: true) summed per pool and compared with the free quota (reference rule).
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh check quota [--region <region>] [--filter <text>] [--brief] [--config <file>] [--output table|json]

Lists the quota of a region (az cognitiveservices usage list: usage name, current value, limit, unit) and its
model catalog (az cognitiveservices model list: name, version, format, SKUs, capacity default/max, retirement),
then sums the capacity requested by candidates with create: true on accounts in that region per usage pool
(e.g. OpenAI.GlobalStandard.gpt-4.1-mini) and compares it with the free quota (limit - current).

Flags
  --region, --location, -l <r>   Azure region (default umbra.location)
  --filter <text>                Only show quota lines / models containing <text> (case-insensitive)
  --brief                        Skip the full quota and catalog tables (used by preflight)
  --config <file>                Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>                 table | json
  --no-color                     Disable colours
  --help                         This help

Exit codes: 0 OK, 1 not enough quota / model not available, 2 az missing or not signed in
EOF
}

matches() { [[ -z "$FILTER" || "${1,,}" == *"${FILTER,,}"* ]]; }

declare -A _DEPLOYED=()
deployed_names() {  # deployed_names <account> <rg> -> newline list (cached)
  local key="$1|$2"
  if [[ -z "${_DEPLOYED[$key]+x}" ]]; then
    if az_run cognitiveservices account deployment list -n "$1" -g "$2" --query "[].name" -o tsv; then
      _DEPLOYED[$key]=$AZ_OUT
    else
      _DEPLOYED[$key]=""
    fi
  fi
  printf '%s' "${_DEPLOYED[$key]}"
}

main() {
  local region="" brief=0
  FILTER=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -l|--region|--location) need_value "$@"; region=$2; shift 2 ;;
      --filter) need_value "$@"; FILTER=$2; shift 2 ;;
      --brief) brief=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "check quota"
  cfg_load
  [[ -z "$region" ]] && region=$(cfg_get umbra.location)
  [[ -z "$region" ]] && die_usage "--region is required (or set umbra.location)"
  region=${region,,}
  section "Quota and model catalog in $region"
  require_az

  # usage -------------------------------------------------------------------------------------------------------
  local -A q_used=() q_limit=() q_unit=() q_name=()
  local line n_usage=0
  if ! az_run cognitiveservices usage list -l "$region" --query "[].[name.value, currentValue, limit, unit]" -o tsv; then
    fail quota "usage" "could not list quota in $region: $(az_err_summary)"
    umbra_finish
  fi
  az_lines
  local -a usage_lines=("${AZ_LINES[@]}")
  for line in "${AZ_LINES[@]}"; do
    [[ -z "$line" ]] && continue
    split_tsv "$line"
    local key=${F[0],,}
    q_name[$key]=${F[0]}; q_used[$key]=$(fmt_num "${F[1]:-0}"); q_limit[$key]=$(fmt_num "${F[2]:-0}"); q_unit[$key]=${F[3]:-}
    ((n_usage++))
  done

  # requested capacity per pool -----------------------------------------------------------------------------------
  local -A req=() req_ids=()
  local -a pools=()
  local i n id acct arg loc
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    cand_is_foundry "$i" || continue
    [[ "$(cfg_bool "candidates.$i.create" false)" == true ]] || continue
    id=$(cand_get "$i" id); acct=$(cand_account "$i"); arg=$(cand_rg "$i")
    loc=$(account_location "$acct" "$arg")
    if [[ -z "$loc" ]]; then
      warn quota "$id" "account $acct ($arg) not found - cannot determine its region"
      continue
    fi
    [[ "${loc,,}" == "$region" ]] || continue
    local dep
    dep=$(cand_get "$i" deployment_name)
    if grep -qxF -- "$dep" <<< "$(deployed_names "$acct" "$arg")"; then
      info quota "$id" "deployment $dep already exists on $acct - its capacity is already counted in current usage"
      continue
    fi
    local fmt quiet=""
    fmt=$(cand_get "$i" model_format)
    [[ -z "$fmt" && "$(cand_get "$i" type)" == "fireworks" ]] && fmt=Fireworks
    (( brief )) && quiet=quiet
    catalog_check quota "$id" "$region" "$(cand_get "$i" model_name "$(cand_get "$i" model)")" "$fmt" \
      "$(cand_get "$i" model_version)" "$(cand_get "$i" sku)" "$(cand_get "$i" capacity)" "$quiet"
    if [[ -z "$CAT_POOL" ]]; then
      (( brief )) && warn quota "$id" "model not resolvable in the $region catalog - see check foundry"
      continue
    fi
    local pk=${CAT_POOL,,}
    if [[ -z "${req[$pk]+x}" ]]; then pools+=("$pk"); req[$pk]=0; q_name[$pk]=${q_name[$pk]:-$CAT_POOL}; fi
    req[$pk]=$(num_calc "${req[$pk]} + ${CAT_CAPACITY:-0}")
    req_ids[$pk]+="${req_ids[$pk]:+, }$id"
  done

  local pk free
  for pk in "${pools[@]}"; do
    if [[ -z "${q_limit[$pk]+x}" ]]; then
      warn quota "pool ${q_name[$pk]}" "no quota line for this pool in $region (requested ${req[$pk]} by ${req_ids[$pk]}) - the SKU may not be offered here"
      continue
    fi
    free=$(num_calc "${q_limit[$pk]} - ${q_used[$pk]}")
    if num_le "${req[$pk]}" "$free"; then
      pass quota "pool ${q_name[$pk]}" "requested ${req[$pk]} <= free $free (used ${q_used[$pk]} / limit ${q_limit[$pk]}) for ${req_ids[$pk]}"
    else
      fail quota "pool ${q_name[$pk]}" "requested ${req[$pk]} > free $free (used ${q_used[$pk]} / limit ${q_limit[$pk]}) for ${req_ids[$pk]} - lower capacity or request quota: https://aka.ms/oai/quotaincrease"
    fi
  done
  (( ${#pools[@]} == 0 )) && info quota "requested capacity" "no deployments to create (create: true) in $region"

  # tables ------------------------------------------------------------------------------------------------------------
  if (( brief )); then
    if (( ${#pools[@]} > 0 )); then
      add_table "Requested quota in $region" "Usage name" "Requested" "Used" "Limit" "Free" "Unit"
      for pk in "${pools[@]}"; do
        if [[ -n "${q_limit[$pk]+x}" ]]; then
          add_row "${q_name[$pk]}" "${req[$pk]}" "${q_used[$pk]}" "${q_limit[$pk]}" "$(num_calc "${q_limit[$pk]} - ${q_used[$pk]}")" "${q_unit[$pk]}"
        else
          add_row "${q_name[$pk]}" "${req[$pk]}" "-" "-" "-" "-"
        fi
      done
    fi
    info quota "summary" "$n_usage quota line(s) in $region"
    umbra_finish
  fi

  add_table "Quota in $region${FILTER:+ (filter: $FILTER)}" "Usage name" "Used" "Limit" "Free" "Unit"
  for line in "${usage_lines[@]}"; do
    [[ -z "$line" ]] && continue
    split_tsv "$line"
    matches "${F[0]}" || continue
    local u l
    u=$(fmt_num "${F[1]:-0}"); l=$(fmt_num "${F[2]:-0}")
    add_row "${F[0]}" "$u" "$l" "$(num_calc "$l - $u")" "${F[3]:-}"
  done

  local n_models=0
  add_table "Model catalog in $region${FILTER:+ (filter: $FILTER)}" "Model" "Version" "Format" "Lifecycle" "SKU capacity (default/max)" "Retirement"
  if catalog_load "$region"; then
    local row s j caps
    for row in "${CATALOG_ROWS[@]}"; do
      split_tsv "$row"
      matches "${F[1]} ${F[0]}" || continue
      local -a sk=() de=() mx=()
      IFS=, read -r -a sk <<< "${F[6]:-}"
      IFS=, read -r -a de <<< "${F[7]:-}"
      IFS=, read -r -a mx <<< "${F[8]:-}"
      caps=""
      for j in "${!sk[@]}"; do
        s="${sk[j]} $(fmt_num "${de[j]:-}")/$(fmt_num "${mx[j]:-}")"
        caps+="${caps:+; }$s"
      done
      local dep=${F[5]:-}
      [[ "$dep" == "null" ]] && dep=""
      add_row "${F[1]}" "${F[2]}" "${F[0]}" "${F[3]:-}" "$caps" "${dep:0:10}"
      ((n_models++))
    done
  else
    warn quota "catalog" "could not list the model catalog in $region: $CATALOG_ERROR"
  fi
  info quota "summary" "$n_usage quota line(s), $n_models catalog model version(s) shown in $region"
  umbra_finish
}

main "$@"
