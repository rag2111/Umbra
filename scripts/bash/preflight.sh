#!/usr/bin/env bash
# umbra preflight - runs every readiness check (config, permissions, APIM, Foundry accounts, quota, providers),
# prints a READY / NOT READY verdict and saves reports/preflight-<yyyy-MM-dd-HHmmss>.json.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh preflight [--vault <name>] [--no-report] [--config <file>] [--output table|json]

Runs, in order:
  1. config validate
  2. check permissions
  3. check apim
  4. check foundry for the production account, every Foundry candidate account and the judge account
     (accounts deploy will create - create: true - are reported as INFO with a catalog check of their deployments)
  5. check quota --brief for umbra.location and the region of every Foundry account (existing or to create): free
     quota for the production, candidate and judge deployments deploy would create
  6. check provider for every provider family in the configuration (fireworks / baseten: *-foundry candidates,
     production / judge with model_format Fireworks / Baseten, and external endpoints on their APIs - this checks the
     subscription feature Fireworks.EnableDeploy / Baseten.EnableDeploy; external: other external candidates)
then prints a per-area summary and the verdict READY (no FAIL) or NOT READY, and writes
reports/preflight-<yyyy-MM-dd-HHmmss>.json: { timestamp, config, subscription, verdict, checks: [{status, area,
check, detail}], tables: [{title, header, rows}] }.

Flags
  --vault <name>    Key Vault holding provider API keys (forwarded to check provider)
  --no-report       Do not write the JSON report
  --config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>    table | json
  --no-color        Disable colours
  --help            This help

Exit codes: 0 READY, 1 NOT READY (at least one FAIL), 2 prerequisites missing (az not installed / not signed in)
EOF
}

SCRIPTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CHILD_PREREQ=0

run_child() {  # run_child <section title> <script> [args...]
  local title=$1 script=$2 out rc line kind a b c d
  shift 2
  section "$title"
  out=$(bash "$SCRIPTS_DIR/$script" --config "$UMBRA_CONFIG_PATH" --output records "$@")
  rc=$?
  local n_before=${#R_STATUS[@]}
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    kind=${line%%$'\t'*}
    case "$kind" in
      R)
        IFS=$'\t' read -r _ a b c d <<< "$line"
        add_result "$a" "$b" "$c" "$d" ;;
      T)
        local rest=${line#T$'\t'} t h
        t=${rest%%$'\t'*}; h=${rest#*$'\t'}
        local -a hc=()
        IFS=$US read -r -a hc <<< "$h"
        add_table "$t" "${hc[@]}" ;;
      W)
        local -a rc_cells=()
        IFS=$US read -r -a rc_cells <<< "${line#W$'\t'}"
        add_row "${rc_cells[@]}" ;;
    esac
  done <<< "$out"
  (( rc == 2 )) && CHILD_PREREQ=1
  if (( rc != 0 && ${#R_STATUS[@]} == n_before )); then
    add_result FAIL preflight "$script" "exited with code $rc without reporting a result"
  fi
  return 0
}

finish_preflight() {
  local code verdict np nw nf ni report="" area a
  (( CHILD_PREREQ )) && UMBRA_PREREQ_FAILED=1
  code=$(umbra_exit_code)
  if [[ "$code" == "0" ]]; then verdict="READY"; else verdict="NOT READY"; fi
  set_extra verdict "$verdict"
  section "Summary"
  local -a areas=()
  for a in "${R_AREA[@]}"; do in_list "$a" "${areas[@]}" || areas+=("$a"); done
  add_table "Preflight summary" "Area" "PASS" "WARN" "FAIL" "INFO"
  local i p w f n
  for area in "${areas[@]}"; do
    p=0; w=0; f=0; n=0
    for ((i = 0; i < ${#R_STATUS[@]}; i++)); do
      [[ "${R_AREA[i]}" == "$area" ]] || continue
      case "${R_STATUS[i]}" in PASS) ((p++)) ;; WARN) ((w++)) ;; FAIL) ((f++)) ;; *) ((n++)) ;; esac
    done
    add_row "$area" "$p" "$w" "$f" "$n"
  done
  np=$(count_status PASS); nw=$(count_status WARN); nf=$(count_status FAIL); ni=$(count_status INFO)
  if (( ! NO_REPORT )); then
    mkdir -p "$UMBRA_REPORTS_DIR"
    report="$UMBRA_REPORTS_DIR/preflight-$(date +%Y-%m-%d-%H%M%S).json"
    render_json "$code" > "$report"
  fi
  case "$UMBRA_OUTPUT" in
    json) render_json "$code" ;;
    records) _flush_tables; printf 'E\t%s\n' "$code" ;;
    *)
      _flush_tables
      local vc=$C_PASS
      [[ "$verdict" != "READY" ]] && vc=$C_FAIL
      printf '\n%sSummary:%s %s PASS, %s WARN, %s FAIL, %s INFO\n' "$C_BOLD" "$C_RESET" "$np" "$nw" "$nf" "$ni"
      printf '%sVerdict: %s%s\n' "$C_BOLD$vc" "$verdict" "$C_RESET"
      [[ -n "$report" ]] && printf 'Report:  %s\n' "$report" ;;
  esac
  exit "$code"
}

main() {
  local vault=""
  NO_REPORT=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --vault) need_value "$@"; vault=$2; shift 2 ;;
      --no-report) NO_REPORT=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "preflight"
  cfg_load

  run_child "Configuration" config-validate.sh

  section "Azure CLI"
  if ! command -v az >/dev/null 2>&1; then
    add_result FAIL prereq "azure-cli" "Azure CLI (az) not found on PATH - install it: https://aka.ms/installazurecli"
    UMBRA_PREREQ_FAILED=1
    set_extra subscription ""
    finish_preflight
  fi
  if ! az_try_login; then
    add_result FAIL prereq "az-login" "not signed in to the Azure CLI - run: az login ($(az_err_summary))"
    UMBRA_PREREQ_FAILED=1
    set_extra subscription ""
    finish_preflight
  fi
  set_extra subscription "$AZ_SUB_NAME ($AZ_SUB_ID)"
  add_result PASS prereq "az-login" "$AZ_USER on $AZ_SUB_NAME ($AZ_SUB_ID)"

  run_child "Permissions" check-permissions.sh
  run_child "API Management" check-apim.sh

  # Foundry accounts: production, candidates, judge ----------------------------------------------------------------
  local -a accts=() regions=()
  local i n a r name rg loc
  _add_acct() { [[ -n "$1" && -n "$2" ]] || return 0; in_list "$1|$2" "${accts[@]}" || accts+=("$1|$2"); }
  if [[ "$(cfg_get production.type foundry)" == "foundry" ]]; then
    _add_acct "$(cfg_get production.foundry_account_name)" "$(cfg_get production.foundry_resource_group)"
  fi
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    cand_is_foundry "$i" && _add_acct "$(cand_account "$i")" "$(cand_rg "$i")"
  done
  if [[ "$(cfg_get judge.type)" == "foundry" ]]; then
    _add_acct "$(judge_account)" "$(judge_rg)"
  fi
  for a in "${accts[@]}"; do
    name=${a%%|*}; rg=${a#*|}
    run_child "Foundry account $name" check-foundry.sh --name "$name" --rg "$rg"
  done

  # Quota: umbra.location + every Foundry account region -------------------------------------------------------------
  r=$(cfg_get umbra.location); [[ -n "$r" ]] && regions+=("${r,,}")
  foundry_targets_load
  local k
  for a in "${accts[@]}"; do
    loc=$(account_location "${a%%|*}" "${a#*|}")
    if [[ -z "$loc" ]]; then  # not created yet: the region deploy will create it in
      for ((k = 0; k < ${#T_ACCT[@]}; k++)); do
        [[ "${T_ACCT[k]}|${T_RG[k]}" == "$a" ]] && { loc=${T_LOC[k]}; break; }
      done
    fi
    [[ -n "$loc" ]] && ! in_list "${loc,,}" "${regions[@]}" && regions+=("${loc,,}")
  done
  for r in "${regions[@]}"; do
    run_child "Quota $r" check-quota.sh --region "$r" --brief
  done

  # Providers -----------------------------------------------------------------------------------------------------------
  local -a provs=()
  local t
  for ((i = 0; i < n; i++)); do
    t=$(cand_provider "$i")
    [[ "$t" == "foundry" ]] && continue
    in_list "$t" "${provs[@]}" || provs+=("$t")
  done
  for ((k = 0; k < ${#T_FMT[@]}; k++)); do  # production / judge deployed from Fireworks or Baseten models
    case "$(lower "${T_FMT[k]}")" in fireworks|baseten) t=$(lower "${T_FMT[k]}"); in_list "$t" "${provs[@]}" || provs+=("$t") ;; esac
  done
  for t in "${provs[@]}"; do
    if [[ -n "$vault" ]]; then run_child "Provider $t" check-provider.sh --provider "$t" --vault "$vault"
    else run_child "Provider $t" check-provider.sh --provider "$t"; fi
  done
  finish_preflight
}

main "$@"
