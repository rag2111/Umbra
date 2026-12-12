#!/usr/bin/env bash
# umbra check permissions - signed-in identity, subscription, RBAC on every scope UMBRA touches, and the
# resource providers UMBRA needs.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh check permissions [--assignee <object-id>] [--config <file>] [--output table|json]

Checks the signed-in identity (az account show, az ad signed-in-user show / az ad sp show), the subscription,
RBAC on the UMBRA resource group (or the subscription when resource_group.create is true), the APIM resource
group and every Foundry resource group (az role assignment list --include-inherited --include-groups):
  - deployment scope: Owner, or Contributor + User Access Administrator / Role Based Access Control Administrator
  - Key Vault: Key Vault Secrets Officer (or Owner, who can grant it) to store provider API keys
  - APIM: API Management Service Contributor (or Contributor / Owner) on the existing APIM resource group
  - Foundry: Contributor (or Cognitive Services Contributor) to create missing accounts / projects / deployments
    (create: true; a missing resource group is checked on the subscription), rights to grant roles to managed
    identities, and Cognitive Services OpenAI User / User for keyless test calls and the judge
and that the resource providers are registered (Microsoft.ApiManagement, CognitiveServices, EventHub, KeyVault,
Storage, Web, App, OperationalInsights, Insights, DocumentDB when results_store is cosmos).

Flags
  --assignee <id>   Object id to check instead of the signed-in identity (e.g. a deployment service principal)
  --config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>    table | json
  --no-color        Disable colours
  --help            This help

Exit codes: 0 OK, 1 missing permission / provider, 2 az missing or not signed in
EOF
}

ROLES=()
has_role() {
  local r
  for r in "${ROLES[@]}"; do [[ "${r,,}" == "${1,,}" ]] && return 0; done
  return 1
}
has_any() { local r; for r in "$@"; do has_role "$r" && return 0; done; return 1; }

roles_at() {  # roles_at <scope> -> ROLES ; returns 1 on error
  ROLES=()
  if ! az_run role assignment list --assignee "$OID" --scope "$1" --include-inherited --include-groups \
      --query "[].roleDefinitionName" -o tsv; then
    return 1
  fi
  local l
  az_lines
  for l in "${AZ_LINES[@]}"; do [[ -n "$l" ]] && ! has_role "$l" && ROLES+=("$l"); done
  return 0
}

roles_label() { if (( ${#ROLES[@]} == 0 )); then printf 'no roles'; else local IFS=,; printf '%s' "${ROLES[*]}" | sed 's/,/, /g'; fi; }

main() {
  local assignee=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --assignee) need_value "$@"; assignee=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "check permissions"
  cfg_load
  section "Permissions"
  require_az

  # identity --------------------------------------------------------------------------------------------------
  OID=$assignee
  if [[ -z "$OID" ]]; then
    if [[ "$AZ_USER_TYPE" == "user" ]]; then
      az_run ad signed-in-user show --query id -o tsv && OID=${AZ_OUT%$'\n'}
    else
      az_run ad sp show --id "$AZ_USER" --query id -o tsv && OID=${AZ_OUT%$'\n'}
    fi
  fi
  if [[ -n "$OID" ]]; then
    pass permissions "identity" "$AZ_USER_TYPE $AZ_USER (object id $OID)"
  else
    warn permissions "identity" "$AZ_USER_TYPE $AZ_USER - object id not resolvable ($(az_err_summary)); pass --assignee <object-id>"
  fi
  if [[ "${AZ_SUB_STATE:-Enabled}" == "Enabled" ]]; then
    pass permissions "subscription" "$AZ_SUB_NAME ($AZ_SUB_ID), tenant $AZ_TENANT"
  else
    fail permissions "subscription" "$AZ_SUB_NAME ($AZ_SUB_ID) is $AZ_SUB_STATE"
  fi

  local sub="/subscriptions/$AZ_SUB_ID"
  local rg create apim_rg apim_mode deploy_scope deploy_label
  rg=$(cfg_get umbra.resource_group.name); create=$(cfg_bool umbra.resource_group.create true)
  apim_rg=$(cfg_get apim.resource_group); apim_mode=$(cfg_get apim.mode existing)
  if [[ "$create" == true ]]; then
    deploy_scope=$sub; deploy_label="subscription (creates $rg)"
  else
    deploy_scope="$sub/resourceGroups/$rg"; deploy_label="resource group $rg"
  fi

  add_table "Role assignments ($AZ_USER)" "Scope" "Purpose" "Roles"

  if [[ -n "$OID" ]]; then
    # deployment scope --------------------------------------------------------------------------------------
    if roles_at "$deploy_scope"; then
      add_row "$deploy_scope" "UMBRA resources" "$(roles_label)"
      if has_role Owner; then
        pass permissions "deploy scope" "Owner on $deploy_label"
      elif has_role Contributor && has_any "User Access Administrator" "Role Based Access Control Administrator"; then
        pass permissions "deploy scope" "Contributor + role assignment rights on $deploy_label"
      elif has_role Contributor; then
        fail permissions "deploy scope" "Contributor on $deploy_label but no User Access Administrator / Role Based Access Control Administrator - Terraform cannot create the managed identity role assignments"
      else
        fail permissions "deploy scope" "$(roles_label) on $deploy_label - needs Owner, or Contributor + User Access Administrator"
      fi
      if has_any "Key Vault Secrets Officer" "Key Vault Administrator"; then
        pass permissions "key vault secrets" "Key Vault Secrets Officer/Administrator on $deploy_label"
      elif has_any Owner "User Access Administrator" "Role Based Access Control Administrator"; then
        info permissions "key vault secrets" "no Key Vault Secrets Officer yet - you can grant it (needed by provider register to store API keys)"
      else
        warn permissions "key vault secrets" "no Key Vault Secrets Officer (or Owner) on $deploy_label - provider register cannot store API keys"
      fi
    else
      if [[ "$create" != true ]] && az_not_found; then
        fail permissions "deploy scope" "resource group $rg not found (resource_group.create is false)"
      else
        warn permissions "deploy scope" "could not list role assignments on $deploy_scope: $(az_err_summary)"
      fi
    fi

    # APIM --------------------------------------------------------------------------------------------------
    local apim_scope="$sub/resourceGroups/$apim_rg"
    if roles_at "$apim_scope"; then
      add_row "$apim_scope" "API Management ($apim_mode)" "$(roles_label)"
      if [[ "$apim_mode" == "existing" ]]; then
        if has_any Owner Contributor "API Management Service Contributor"; then
          pass permissions "apim scope" "$(roles_label) on $apim_rg - can add UMBRA objects to $(cfg_get apim.name)"
        else
          fail permissions "apim scope" "$(roles_label) on $apim_rg - needs API Management Service Contributor (or Contributor) on the existing APIM"
        fi
      else
        if has_any Owner Contributor; then
          pass permissions "apim scope" "$(roles_label) on $apim_rg - can create $(cfg_get apim.name)"
        else
          fail permissions "apim scope" "$(roles_label) on $apim_rg - needs Contributor (or Owner) to create the APIM"
        fi
      fi
    else
      if [[ "$apim_mode" == "new" && "$create" == true && "$apim_rg" == "$rg" ]]; then
        info permissions "apim scope" "APIM resource group $apim_rg will be created (covered by the subscription scope)"
      else
        warn permissions "apim scope" "could not list role assignments on $apim_scope: $(az_err_summary)"
      fi
    fi

    # Foundry resource groups ---------------------------------------------------------------------------------
    local -a frgs=() fcreate=()
    local i n r found
    _add_frg() {
      local x
      for x in "${frgs[@]}"; do [[ "$x" == "$1" ]] && return 0; done
      [[ -n "$1" ]] && frgs+=("$1")
    }
    foundry_targets_load
    local k
    for ((k = 0; k < ${#T_RG[@]}; k++)); do
      _add_frg "${T_RG[k]}"
      [[ "${T_CREATE[k]}" == true ]] && fcreate+=("${T_RG[k]}")
    done
    n=$(cand_count)
    for ((i = 0; i < n; i++)); do
      cand_is_foundry "$i" && _add_frg "$(cand_rg "$i")"
    done
    [[ "$(cfg_get judge.type)" == "foundry" ]] && _add_frg "$(judge_rg)"
    for r in "${frgs[@]}"; do
      local fscope="$sub/resourceGroups/$r"
      if ! roles_at "$fscope"; then
        if az_not_found && in_list "$r" "${fcreate[@]}"; then
          # Missing resource group deploy will create: the roles that count are the subscription ones.
          fscope=$sub
          if ! roles_at "$fscope"; then
            warn permissions "foundry $r" "could not list role assignments on $fscope: $(az_err_summary)"
            continue
          fi
          info permissions "foundry $r" "resource group not found - deploy creates it; checking roles on the subscription"
        else
          warn permissions "foundry $r" "could not list role assignments on $fscope: $(az_err_summary)"
          continue
        fi
      fi
      add_row "$fscope" "Foundry" "$(roles_label)"
      found=0
      in_list "$r" "${fcreate[@]}" && found=1
      if (( found )); then
        if has_any Owner Contributor "Cognitive Services Contributor"; then
          pass permissions "foundry $r" "$(roles_label) - can create missing Foundry accounts, projects and deployments (create: true)"
        else
          fail permissions "foundry $r" "$(roles_label) - create: true needs Contributor (or Cognitive Services Contributor when only deployments are missing)"
        fi
      elif (( ${#ROLES[@]} > 0 )); then
        pass permissions "foundry $r" "$(roles_label) - can read the Foundry accounts and deployments"
      else
        fail permissions "foundry $r" "no roles on $r - UMBRA must at least read the Foundry accounts"
      fi
      if has_any Owner "User Access Administrator" "Role Based Access Control Administrator"; then
        pass permissions "foundry $r grants" "can grant Cognitive Services User to the APIM / dispatcher managed identities"
      else
        fail permissions "foundry $r grants" "cannot create role assignments on $r - Terraform must grant Cognitive Services User to the APIM / dispatcher identities (needs Owner, User Access Administrator or RBAC Administrator)"
      fi
      if has_any Owner "Cognitive Services OpenAI User" "Cognitive Services OpenAI Contributor" "Cognitive Services User" "Azure AI Developer" "Azure AI User"; then
        pass permissions "foundry $r data" "data-plane access for candidates test and the keyless judge"
      else
        warn permissions "foundry $r data" "no Cognitive Services OpenAI User / Cognitive Services User - candidates test and the keyless judge will get 401/403"
      fi
    done
  fi

  # resource providers ----------------------------------------------------------------------------------------
  local -a req_rp=(Microsoft.ApiManagement Microsoft.CognitiveServices Microsoft.EventHub Microsoft.KeyVault
    Microsoft.Storage Microsoft.OperationalInsights Microsoft.Insights)
  local -a opt_rp=()
  local hosting store
  hosting=$(cfg_get dispatcher.hosting function); store=$(cfg_get capture.results_store blob)
  if [[ "$hosting" == "containerapp_job" ]]; then req_rp+=(Microsoft.App); opt_rp+=(Microsoft.Web)
  else req_rp+=(Microsoft.Web); opt_rp+=(Microsoft.App); fi
  if [[ "$store" == "cosmos" ]]; then req_rp+=(Microsoft.DocumentDB); else opt_rp+=(Microsoft.DocumentDB); fi
  if az_run provider list --query "[].[namespace, registrationState]" -o tsv; then
    local -A rp_state=()
    local line ns st
    az_lines
    for line in "${AZ_LINES[@]}"; do split_tsv "$line"; rp_state[${F[0],,}]=${F[1]:-}; done
    add_table "Resource providers" "Namespace" "Required" "State"
    for ns in "${req_rp[@]}" "${opt_rp[@]}"; do
      st=${rp_state[${ns,,}]:-NotRegistered}
      if in_list "$ns" "${req_rp[@]}"; then
        add_row "$ns" "yes" "$st"
        case "$st" in
          Registered) pass permissions "rp $ns" "Registered" ;;
          Registering) warn permissions "rp $ns" "Registering - wait until Registered" ;;
          *) fail permissions "rp $ns" "$st - run: az provider register -n $ns" ;;
        esac
      else
        add_row "$ns" "no" "$st"
        info permissions "rp $ns" "$st (not needed with the current configuration)"
      fi
    done
  else
    fail permissions "resource providers" "could not list resource providers: $(az_err_summary)"
  fi
  umbra_finish
}

main "$@"
