#!/usr/bin/env bash
# umbra env - writes .umbra/env (Bash) and .umbra/env.ps1 (PowerShell) from the Terraform outputs, including
# the APIM subscription key (az rest listSecrets). Both files are mode 600. Reference write-env.sh equivalent.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh env [--outputs <file>] [--apim-subscription <name>] [--skip-key] [--config <file>] [--output table|json]

Reads the Terraform outputs (terraform output -json, saved to .umbra/outputs.json; or --outputs <file>) and
writes .umbra/env and .umbra/env.ps1 with (Terraform output -> variable; outputs from infra/terraform/outputs.tf):
  apim_gateway_url -> UMBRA_GATEWAY_URL           umbra_api_path -> UMBRA_API_PATH
  umbra_api_base_url -> UMBRA_ENDPOINT            resource_group_name -> UMBRA_RESOURCE_GROUP
  key_vault_name -> UMBRA_KEYVAULT_NAME           key_vault_uri -> UMBRA_KEYVAULT_URI
  results_storage_account -> UMBRA_RESULTS_ACCOUNT  results_container -> UMBRA_RESULTS_CONTAINER (default captures)
  results_store -> UMBRA_RESULTS_STORE            cosmos_endpoint -> UMBRA_COSMOS_ENDPOINT
  scoreboard_url -> UMBRA_SCOREBOARD_URL          scoreboard_storage_account -> UMBRA_SCOREBOARD_ACCOUNT
  event_hub_namespace -> UMBRA_EVENTHUB_NAMESPACE   event_hub_name -> UMBRA_EVENTHUB_NAME
  dispatcher_name -> UMBRA_DISPATCHER_NAME        dispatcher_hosting -> UMBRA_DISPATCHER_HOSTING
  shadow_mode -> UMBRA_SHADOW_MODE                application_insights_name -> UMBRA_APPINSIGHTS_NAME
  plus UMBRA_CONFIG, UMBRA_APIM_NAME / UMBRA_APIM_RESOURCE_GROUP (from the config), UMBRA_APIM_SUBSCRIPTION and
  UMBRA_APIM_KEY = primary key of the APIM subscription umbra-clients (az rest POST
  .../service/<apim>/subscriptions/umbra-clients/listSecrets, as in the subscription_key_instructions output).
Missing outputs fall back to the configuration where possible.
Load the file with:  source .umbra/env      (PowerShell:  . ./.umbra/env.ps1)

Flags
  --outputs <file>            Terraform outputs JSON (default: refresh from terraform, else .umbra/outputs.json)
  --apim-subscription <name>  APIM subscription whose key is retrieved (default umbra-clients)
  --skip-key                  Do not retrieve the APIM subscription key
  --config <file>             Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>              table | json
  --no-color                  Disable colours
  --help                      This help

Exit codes: 0 written, 1 gateway URL missing / write failed, 2 no Terraform outputs or az missing
EOF
}

sh_quote() { local v=${1//\'/\'\\\'\'}; printf "'%s'" "$v"; }
ps_quote() { local v=${1//\'/\'\'}; printf "'%s'" "$v"; }

main() {
  local outputs="" apim_sub="" skip_key=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --outputs) need_value "$@"; outputs=$2; shift 2 ;;
      --apim-subscription) need_value "$@"; apim_sub=$2; shift 2 ;;
      --skip-key) skip_key=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "env"
  cfg_load
  section "Environment files"
  mkdir -p "$UMBRA_STATE_DIR"
  local saved="$UMBRA_STATE_DIR/outputs.json"
  if [[ -n "$outputs" ]]; then
    [[ -f "$outputs" ]] || prereq_fail "outputs" "file not found: $outputs"
    if [[ "$(abs_path "$outputs")" != "$(abs_path "$saved")" ]]; then
      (umask 077; cp "$outputs" "$saved"); chmod 600 "$saved"
    fi
    info env "outputs" "from $outputs"
  elif command -v terraform >/dev/null 2>&1 && [[ -d "$TF_DIR/.terraform" || -f "$TF_DIR/terraform.tfstate" ]] &&
       (umask 077; terraform -chdir="$TF_DIR" output -json > "$saved.new" 2>/dev/null) && [[ -s "$saved.new" && "$(<"$saved.new")" != "{}" ]]; then
    mv "$saved.new" "$saved"; chmod 600 "$saved"
    info env "outputs" "refreshed from terraform output -json"
  elif [[ -f "$saved" ]]; then
    rm -f "$saved.new"
    info env "outputs" "from $saved"
  else
    rm -f "$saved.new"
    prereq_fail "outputs" "no Terraform outputs - run ./umbra.sh deploy first (or pass --outputs <file>)"
  fi

  local -a names=() values=()
  _set() { names+=("$1"); values+=("$2"); }
  local gw api ep
  gw=$(tf_output apim_gateway_url); gw=${gw%/}
  api=$(tf_output umbra_api_path || cfg_get apim.api_path umbra/openai)
  ep=$(tf_output umbra_api_base_url || { [[ -n "$gw" ]] && printf '%s/%s' "$gw" "$api"; }); ep=${ep%/}
  _set UMBRA_CONFIG "$UMBRA_CONFIG_PATH"
  _set UMBRA_GATEWAY_URL "$gw"
  _set UMBRA_API_PATH "$api"
  _set UMBRA_ENDPOINT "$ep"
  _set UMBRA_APIM_NAME "$(cfg_get apim.name)"
  _set UMBRA_APIM_RESOURCE_GROUP "$(cfg_get apim.resource_group)"
  _set UMBRA_RESOURCE_GROUP "$(tf_output resource_group_name || cfg_get umbra.resource_group.name)"
  _set UMBRA_KEYVAULT_NAME "$(tf_output key_vault_name)"
  _set UMBRA_KEYVAULT_URI "$(tf_output key_vault_uri)"
  _set UMBRA_RESULTS_ACCOUNT "$(tf_output results_storage_account)"
  _set UMBRA_RESULTS_CONTAINER "$(tf_output results_container || printf 'captures')"
  _set UMBRA_RESULTS_STORE "$(tf_output results_store || cfg_get capture.results_store blob)"
  _set UMBRA_COSMOS_ENDPOINT "$(tf_output cosmos_endpoint)"
  _set UMBRA_SCOREBOARD_URL "$(tf_output scoreboard_url)"
  _set UMBRA_SCOREBOARD_ACCOUNT "$(tf_output scoreboard_storage_account)"
  _set UMBRA_EVENTHUB_NAMESPACE "$(tf_output event_hub_namespace)"
  _set UMBRA_EVENTHUB_NAME "$(tf_output event_hub_name || cfg_get capture.event_hub.name)"
  _set UMBRA_DISPATCHER_NAME "$(tf_output dispatcher_name)"
  _set UMBRA_DISPATCHER_HOSTING "$(tf_output dispatcher_hosting || cfg_get dispatcher.hosting function)"
  _set UMBRA_SHADOW_MODE "$(tf_output shadow_mode || cfg_get apim.shadow.mode eventhub)"
  _set UMBRA_APPINSIGHTS_NAME "$(tf_output application_insights_name)"
  [[ -z "$apim_sub" ]] && apim_sub=umbra-clients
  _set UMBRA_APIM_SUBSCRIPTION "$apim_sub"

  if [[ -z "$gw" ]]; then
    fail env "gateway" "no apim_gateway_url in the Terraform outputs"
  else
    pass env "gateway" "$ep"
  fi

  local key=""
  if (( skip_key )); then
    info env "apim key" "skipped (--skip-key)"
  else
    require_az
    local apim apim_rg
    apim=$(cfg_get apim.name); apim_rg=$(cfg_get apim.resource_group)
    if az_run rest --method post --url "https://management.azure.com/subscriptions/$AZ_SUB_ID/resourceGroups/$apim_rg/providers/Microsoft.ApiManagement/service/$apim/subscriptions/$apim_sub/listSecrets?api-version=2022-08-01" --query primaryKey -o tsv; then
      key=${AZ_OUT%$'\n'}
      pass env "apim key" "primary key of APIM subscription '$apim_sub' retrieved ($(mask_secret "$key"))"
    else
      warn env "apim key" "could not read the key of APIM subscription '$apim_sub': $(az_err_summary)"
    fi
  fi
  _set UMBRA_APIM_KEY "$key"

  local f="$UMBRA_STATE_DIR/env" fp="$UMBRA_STATE_DIR/env.ps1" i
  (
    umask 077
    {
      echo "# UMBRA environment - generated by ./umbra.sh env on $(timestamp_iso). Contains a secret: do not commit."
      for i in "${!names[@]}"; do printf 'export %s=%s\n' "${names[i]}" "$(sh_quote "${values[i]}")"; done
    } > "$f"
    {
      echo "# UMBRA environment - generated by ./umbra.sh env on $(timestamp_iso). Contains a secret: do not commit."
      for i in "${!names[@]}"; do printf '$env:%s = %s\n' "${names[i]}" "$(ps_quote "${values[i]}")"; done
    } > "$fp"
  ) || { fail env "write" "could not write $f"; umbra_finish; }
  chmod 600 "$f" "$fp"
  add_table "Environment ($f)" "Variable" "Value"
  for i in "${!names[@]}"; do
    if [[ "${names[i]}" == "UMBRA_APIM_KEY" && -n "${values[i]}" ]]; then add_row "${names[i]}" "$(mask_secret "${values[i]}")"
    else add_row "${names[i]}" "${values[i]}"; fi
  done
  pass env "files" "$f and $fp written (mode 600)"
  info env "usage" "source .umbra/env   |   PowerShell: . ./.umbra/env.ps1"
  umbra_finish
}

main "$@"
