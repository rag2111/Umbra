#!/usr/bin/env bash
# umbra destroy - terraform destroy with the same configuration. Only UMBRA-created resources are destroyed (including
# Foundry resources deploy created); pre-existing APIM / Foundry resources are Terraform data sources, never touched.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh destroy [--yes] [--purge] [--config <file>] [--output table|json]

  1. Lists the resources in the Terraform state (terraform state list, data sources excluded) = what will be destroyed
  2. Asks for confirmation (type the environment name) unless --yes
  3. terraform -chdir=infra/terraform destroy -input=false -auto-approve -var config_path=<absolute config path>
     -var subscription_id=<active az subscription> [-var-file=.umbra/foundry-provision.tfvars.json]
  4. --purge: purges the soft-deleted UMBRA Key Vault (az keyvault purge) and, with apim.mode new, the soft-deleted
     APIM (az apim deletedservice purge) so the names can be reused immediately
  5. Removes .umbra/outputs.json, .umbra/env, .umbra/env.ps1 and .umbra/foundry-provision.tfvars.json (stale)
Foundry resource groups / accounts (purged, so the name can be reused) / projects / deployments created by deploy
are destroyed. Pre-existing resources (apim.mode existing, Foundry resources that already existed) never are.

Flags
  --yes              Do not ask for confirmation (required when not running in a terminal)
  --purge            Purge soft-deleted Key Vault / APIM after destroy
  --config <file>    Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>     table | json
  --no-color         Disable colours
  --help             This help

Exit codes: 0 destroyed (or nothing to destroy), 1 failed / not confirmed, 2 prerequisites missing
EOF
}

main() {
  local yes=0 purge=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      --purge) purge=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "destroy"
  cfg_load
  section "Destroy UMBRA resources"
  require_terraform
  require_az

  local state line
  local -a res=()
  if ! state=$(terraform -chdir="$TF_DIR" state list 2>/dev/null); then
    info destroy "state" "no Terraform state in $TF_DIR - nothing to destroy"
    umbra_finish
  fi
  add_table "Resources that will be destroyed (terraform state)" "Address"
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == data.* || "$line" == *.data.* ]] && continue
    res+=("$line"); add_row "$line"
  done <<< "$state"
  if (( ${#res[@]} == 0 )); then
    info destroy "state" "the Terraform state holds no UMBRA resource - nothing to destroy"
    umbra_finish
  fi
  info destroy "scope" "${#res[@]} UMBRA resource(s), including Foundry resource groups / accounts / projects / deployments deploy created; pre-existing APIM and Foundry resources are data sources and stay untouched"

  local kv
  kv=$(terraform -chdir="$TF_DIR" output -raw key_vault_name 2>/dev/null || tf_output key_vault_name keyvault_name || true)
  local envname
  envname=$(cfg_get umbra.environment dev)
  if (( ! yes )); then
    if [[ -t 0 ]]; then
      _flush_tables
      local ans=""
      read -r -p "Type the environment name '$envname' to destroy ${#res[@]} resource(s): " ans
      if [[ "$ans" != "$envname" ]]; then
        fail destroy "confirm" "not confirmed - nothing destroyed"
        umbra_finish
      fi
    else
      fail destroy "confirm" "not running in a terminal - pass --yes to destroy"
      umbra_finish
    fi
  fi
  local -a tfvars=(-var "config_path=$UMBRA_CONFIG_PATH" -var "subscription_id=$AZ_SUB_ID")
  [[ -f "$UMBRA_STATE_DIR/foundry-provision.tfvars.json" ]] && tfvars+=("-var-file=$UMBRA_STATE_DIR/foundry-provision.tfvars.json")
  if ! run_cmd terraform -chdir="$TF_DIR" destroy -input=false -auto-approve "${tfvars[@]}"; then
    fail destroy "terraform destroy" "failed - rerun ./umbra.sh destroy (idempotent)"
    umbra_finish
  fi
  pass destroy "terraform destroy" "${#res[@]} resource(s) destroyed"

  if (( purge )); then
    if [[ -n "$kv" ]]; then
      if az_run keyvault purge --name "$kv"; then pass destroy "purge key vault" "$kv purged"
      else warn destroy "purge key vault" "$kv: $(az_err_summary)"; fi
    else
      info destroy "purge key vault" "Key Vault name unknown - nothing purged"
    fi
    if [[ "$(cfg_get apim.mode existing)" == "new" ]]; then
      local apim loc
      apim=$(cfg_get apim.name); loc=$(cfg_get umbra.location)
      if az_run apim deletedservice purge --service-name "$apim" --location "$loc"; then pass destroy "purge apim" "$apim purged"
      else warn destroy "purge apim" "$apim: $(az_err_summary)"; fi
    fi
  fi
  rm -f "$UMBRA_STATE_DIR/outputs.json" "$UMBRA_STATE_DIR/env" "$UMBRA_STATE_DIR/env.ps1" "$UMBRA_STATE_DIR/foundry-provision.tfvars.json"
  info destroy "local files" "removed .umbra/outputs.json, .umbra/env, .umbra/env.ps1, .umbra/foundry-provision.tfvars.json"
  umbra_finish
}

main "$@"
