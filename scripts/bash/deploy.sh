#!/usr/bin/env bash
# umbra deploy - preflight, then terraform init / plan / apply of infra/terraform with the UMBRA config, then
# .umbra/outputs.json and .umbra/env. Terraform is the only non-az tool the operator scripts call.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh deploy [--plan-only] [--auto-approve] [--skip-preflight] [--dispatcher-package <zip>]
                         [--config <file>] [--output table|json]

  1. ./umbra.sh preflight (unless --skip-preflight); stops on NOT READY
  2. terraform -chdir=infra/terraform init -input=false
  3. terraform -chdir=infra/terraform plan -input=false -var config_path=<absolute config path>
     -var subscription_id=<active az subscription> [-var dispatcher_package_path=<zip>] -out tfplan
  4. terraform -chdir=infra/terraform apply -input=false tfplan  (asks for confirmation unless --auto-approve)
  5. terraform output -json > .umbra/outputs.json (mode 600) and ./umbra.sh env
Idempotent: re-running applies only the differences. Existing APIM / Foundry resources are Terraform data
sources and are never modified beyond the UMBRA objects.

Flags
  --plan-only        Stop after the plan (tfplan is kept in infra/terraform)
  --auto-approve     Apply without asking (required when not running in a terminal)
  --skip-preflight   Do not run preflight first
  --dispatcher-package <zip>  Pre-built Shadow Dispatcher zip (Terraform variable dispatcher_package_path)
  --config <file>    Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>     table | json (Terraform output then goes to stderr)
  --no-color         Disable colours
  --help             This help

Exit codes: 0 deployed (or planned), 1 preflight NOT READY / Terraform failed / not confirmed, 2 prerequisites missing
EOF
}

main() {
  local plan_only=0 auto=0 skip_pf=0 pkg=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --plan-only) plan_only=1; shift ;;
      --auto-approve) auto=1; shift ;;
      --skip-preflight) skip_pf=1; shift ;;
      --dispatcher-package) need_value "$@"; pkg=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "deploy"
  cfg_load
  section "Deploy UMBRA ($UMBRA_CONFIG_PATH)"
  require_terraform
  require_az

  if (( ! skip_pf )); then
    local rc
    run_cmd bash "$UMBRA_LIB_DIR/../preflight.sh" --config "$UMBRA_CONFIG_PATH"
    rc=$?
    if (( rc == 2 )); then prereq_fail "preflight" "prerequisites missing (see above)"; fi
    if (( rc != 0 )); then
      fail deploy "preflight" "NOT READY - fix the FAIL lines above or rerun with --skip-preflight"
      umbra_finish
    fi
    pass deploy "preflight" "READY"
  else
    info deploy "preflight" "skipped (--skip-preflight)"
  fi

  if ! run_cmd terraform -chdir="$TF_DIR" init -input=false; then
    fail deploy "terraform init" "failed in $TF_DIR"
    umbra_finish
  fi
  pass deploy "terraform init" "$TF_DIR"
  local -a tfvars=(-var "config_path=$UMBRA_CONFIG_PATH" -var "subscription_id=$AZ_SUB_ID")
  if [[ -n "$pkg" ]]; then
    [[ -f "$pkg" ]] || prereq_fail "dispatcher package" "file not found: $pkg"
    tfvars+=(-var "dispatcher_package_path=$(abs_path "$pkg")")
  fi
  run_cmd terraform -chdir="$TF_DIR" plan -input=false -detailed-exitcode "${tfvars[@]}" -out tfplan
  local prc=$?
  case $prc in
    0) pass deploy "terraform plan" "no changes - infrastructure matches the configuration" ;;
    2) pass deploy "terraform plan" "changes planned - saved to $TF_DIR/tfplan" ;;
    *) fail deploy "terraform plan" "failed (exit $prc)"; umbra_finish ;;
  esac
  if (( plan_only )); then
    info deploy "apply" "skipped (--plan-only) - apply later with: ./umbra.sh deploy --skip-preflight"
    umbra_finish
  fi
  if (( prc == 2 && ! auto )); then
    if [[ -t 0 ]]; then
      local ans=""
      read -r -p "Apply this plan? [y/N] " ans
      if [[ "${ans,,}" != "y" && "${ans,,}" != "yes" ]]; then
        fail deploy "apply" "not confirmed - nothing changed"
        umbra_finish
      fi
    else
      fail deploy "apply" "not running in a terminal - pass --auto-approve to apply"
      umbra_finish
    fi
  fi
  if ! run_cmd terraform -chdir="$TF_DIR" apply -input=false tfplan; then
    fail deploy "terraform apply" "failed - fix the error and rerun ./umbra.sh deploy (idempotent)"
    umbra_finish
  fi
  pass deploy "terraform apply" "applied"
  mkdir -p "$UMBRA_STATE_DIR"
  if (umask 077; terraform -chdir="$TF_DIR" output -json > "$UMBRA_STATE_DIR/outputs.json"); then
    chmod 600 "$UMBRA_STATE_DIR/outputs.json"
    pass deploy "outputs" "$UMBRA_STATE_DIR/outputs.json (mode 600, may contain sensitive values)"
  else
    warn deploy "outputs" "terraform output -json failed"
  fi
  if run_cmd bash "$UMBRA_LIB_DIR/../env.sh" --config "$UMBRA_CONFIG_PATH" --outputs "$UMBRA_STATE_DIR/outputs.json"; then
    pass deploy "env" "$UMBRA_STATE_DIR/env and env.ps1 written"
  else
    warn deploy "env" "./umbra.sh env failed - rerun it after fixing the error"
  fi
  info deploy "next steps" "./umbra.sh provider register --provider <fireworks|baseten> ; ./umbra.sh smoke ; ./umbra.sh evaluate"
  umbra_finish
}

main "$@"
