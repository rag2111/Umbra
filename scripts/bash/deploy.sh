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
  3. Foundry check: the resource group, account, project and deployment of production (type foundry) and of every
     foundry / fireworks-foundry / baseten-foundry candidate. Existing ones are reused unchanged; missing ones
     (create: true, the default) are catalog-validated and handed to Terraform to create; with create: false they
     must exist. Written to .umbra/foundry-provision.tfvars.json (resources already in the Terraform state stay owned).
  4. terraform -chdir=infra/terraform plan -input=false -var config_path=<absolute config path>
     -var subscription_id=<active az subscription> -var-file=.umbra/foundry-provision.tfvars.json
     [-var dispatcher_package_path=<zip>] -out tfplan
  5. terraform -chdir=infra/terraform apply -input=false tfplan  (asks for confirmation unless --auto-approve)
  6. terraform output -json > .umbra/outputs.json (mode 600) and ./umbra.sh env
Idempotent: re-running applies only the differences. Pre-existing APIM / Foundry resources are Terraform data
sources and are never modified beyond the UMBRA objects; Foundry resources created by deploy are owned by
Terraform and removed by ./umbra.sh destroy. --plan-only never creates anything.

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

  local state provision="$UMBRA_STATE_DIR/foundry-provision.tfvars.json" st_err
  umbra_tmp_file tf-state-err; st_err=$UMBRA_TMP
  if ! state=$(terraform -chdir="$TF_DIR" state list 2>"$st_err"); then
    # Without the real state list, resources UMBRA owns would look "existing" and Terraform would plan to delete them.
    if grep -q "No state file was found" "$st_err"; then state=""
    else
      fail deploy "terraform state" "terraform state list failed: $(head -n 3 "$st_err" | tr '\n' ' ')"
      umbra_finish
    fi
  fi
  section "Foundry resources"
  foundry_provision_plan "$provision" "$state" || {
    fail deploy "foundry" "resolve the FAIL lines above (or set create: true) and rerun ./umbra.sh deploy"
    umbra_finish
  }
  local -a tfvars=(-var "config_path=$UMBRA_CONFIG_PATH" -var "subscription_id=$AZ_SUB_ID" "-var-file=$provision")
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
  info deploy "next steps" "./umbra.sh provider register --provider <fireworks|baseten|external> ; ./umbra.sh smoke ; ./umbra.sh evaluate"
  umbra_finish
}

main "$@"
