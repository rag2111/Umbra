#!/usr/bin/env bash
# umbra provider register - one-time provider onboarding: resource providers and the Fireworks.EnableDeploy /
# Baseten.EnableDeploy subscription feature (models on Foundry), Marketplace terms, and the API key in Key Vault.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh provider register --provider fireworks|baseten|external [--wait] [--timeout-minutes 40]
                                    [--vault <name>] [--skip-key] [--config <file>] [--output table|json]

Provider families: fireworks = fireworks-foundry + external candidates on api.fireworks.ai; baseten =
baseten-foundry + external candidates on *.baseten.co; external = every other external candidate.
  1. Azure side (fireworks / baseten): registers Microsoft.CognitiveServices and the subscription feature
     Microsoft.CognitiveServices/Fireworks.EnableDeploy or Baseten.EnableDeploy (models on Foundry). With --wait
     the feature state is polled every 30 s for up to 40 minutes, then the resource provider is re-registered so
     the feature propagates (reference readiness-check behaviour). external: N/A.
  2. Marketplace: az term accept for every candidate with marketplace: { publisher, offer, plan }.
  3. API key (external endpoints of the family): read from FIREWORKS_API_KEY / BASETEN_API_KEY / EXTERNAL_API_KEY
     or prompted securely (hidden input), written with az keyvault secret set --file <temp file, mode 600, deleted
     afterwards> to every secret named by those candidates (api_key_secret / auth.secret, default <id>-api-key).
     Never printed. *-foundry candidates use managed identities and need no key.
Idempotent: registered features, accepted terms and unchanged secrets are left as they are.

Flags
  --provider <name>        fireworks | baseten | external (required)
  --wait                   Poll the EnableDeploy feature registration until Registered (max --timeout-minutes)
  --timeout-minutes <n>    Polling timeout (default 40)
  --vault <name>           Key Vault (default: UMBRA_KEYVAULT_NAME, .umbra/outputs.json, vault tagged umbra)
  --skip-key               Do not store an API key
  --config <file>          Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>           table | json
  --no-color               Disable colours
  --help                   This help

Example
  ./umbra.sh provider register --provider fireworks

Exit codes: 0 OK, 1 a step failed, 2 az missing or not signed in
EOF
}

main() {
  local provider="" vault="" wait=0 timeout=40 skip_key=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --provider) need_value "$@"; provider=${2,,}; shift 2 ;;
      --vault) need_value "$@"; vault=$2; shift 2 ;;
      --wait) wait=1; shift ;;
      --timeout-minutes) need_value "$@"; timeout=$2; shift 2 ;;
      --skip-key) skip_key=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  case "$provider" in fireworks|baseten|external) ;; "") die_usage "--provider is required" ;; *) die_usage "unsupported provider '$provider' (fireworks | baseten | external)" ;; esac
  is_int "$timeout" || die_usage "--timeout-minutes must be an integer"
  umbra_setup "provider register"
  cfg_load
  section "Register provider $provider"
  require_az

  # 1. Azure resource provider + feature --------------------------------------------------------------------------
  if [[ "$provider" == "fireworks" || "$provider" == "baseten" ]]; then
    local ns=Microsoft.CognitiveServices feat st
    feat=$(provider_feature "$provider")
    az_run provider show -n "$ns" --query registrationState -o tsv; st=${AZ_OUT%$'\n'}
    if [[ "$st" == "Registered" ]]; then
      pass provider "azure provider" "$ns already Registered"
    elif az_run provider register -n "$ns"; then
      pass provider "azure provider" "$ns registration requested (was ${st:-unknown})"
    else
      fail provider "azure provider" "could not register $ns: $(az_err_summary)"
    fi
    az_run feature show --namespace "$ns" --name "$feat" --query properties.state -o tsv; st=${AZ_OUT%$'\n'}
    if [[ "$st" == "Registered" ]]; then
      pass provider "feature $feat" "already Registered"
    else
      if az_run feature register --namespace "$ns" --name "$feat" --query properties.state -o tsv; then
        st=${AZ_OUT%$'\n'}
        info provider "feature $feat" "registration requested (state ${st:-Registering})"
      else
        fail provider "feature $feat" "could not register the feature: $(az_err_summary)"
        st=""
      fi
      if [[ -n "$st" && "$st" != "Registered" ]]; then
        if (( wait )); then
          local interval=${UMBRA_POLL_SECONDS:-30} waited=0 limit=$(( timeout * 60 ))
          (( interval < 1 )) && interval=1
          log_info "Waiting for $feat (polling every ${interval}s, up to $timeout minutes) ..."
          while [[ "$st" != "Registered" ]] && (( waited < limit )); do
            sleep "$interval"
            waited=$(( waited + interval ))
            az_run feature show --namespace "$ns" --name "$feat" --query properties.state -o tsv && st=${AZ_OUT%$'\n'}
            log_info "  $feat: $st after ${waited}s"
          done
        fi
      fi
      if [[ "$st" == "Registered" ]]; then
        if az_run provider register -n "$ns"; then
          pass provider "feature $feat" "Registered - $ns re-registered so the feature propagates"
        else
          warn provider "feature $feat" "Registered, but re-registering $ns failed: $(az_err_summary)"
        fi
      elif (( wait )); then
        fail provider "feature $feat" "still ${st:-unknown} after $timeout minutes - rerun later with --wait"
      elif [[ -n "$st" ]]; then
        warn provider "feature $feat" "state $st - approval can take up to 40 minutes: rerun with --wait (the provider is re-registered afterwards)"
      fi
    fi
  else
    info provider "azure provider" "N/A (no Azure resource provider for $provider)"
  fi

  # 2. Marketplace terms ---------------------------------------------------------------------------------------------
  local i n any_mp=0 pub off plan id
  local -a direct=()
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    [[ "$(cand_provider "$i")" == "$provider" ]] || continue
    cand_is_provisioned "$i" || direct+=("$i")
    pub=$(cand_get "$i" marketplace.publisher); off=$(cand_get "$i" marketplace.offer); plan=$(cand_get "$i" marketplace.plan)
    [[ -n "$pub" && -n "$off" && -n "$plan" ]] || continue
    any_mp=1; id=$(cand_get "$i" id)
    if az_run term show --publisher "$pub" --product "$off" --plan "$plan" --query accepted -o tsv && [[ "${AZ_OUT,,}" == true* ]]; then
      pass provider "marketplace $id" "terms already accepted for $pub/$off/$plan"
    elif az_run term accept --publisher "$pub" --product "$off" --plan "$plan"; then
      pass provider "marketplace $id" "terms accepted for $pub/$off/$plan"
    else
      fail provider "marketplace $id" "could not accept terms for $pub/$off/$plan: $(az_err_summary)"
    fi
  done
  (( any_mp )) || info provider "marketplace" "N/A (no Marketplace offer configured)"

  # 3. API key in Key Vault --------------------------------------------------------------------------------------------
  if (( skip_key )); then
    info provider "api key" "skipped (--skip-key)"
    umbra_finish
  fi
  local -a secrets=()
  local s
  for i in "${direct[@]}"; do
    s=$(cand_secret "$i")
    [[ -n "$s" ]] && ! in_list "$s" "${secrets[@]}" && secrets+=("$s")
  done
  if (( ${#secrets[@]} == 0 )); then
    if (( ${#direct[@]} == 0 && n > 0 )) && [[ "$provider" != "external" ]]; then
      info provider "api key" "no external $(provider_label "$provider") candidate - $provider-foundry uses managed identities, no key needed"
      umbra_finish
    fi
    secrets=("$provider-api-key")
    info provider "api key" "no api_key_secret configured - using the default secret name $provider-api-key"
  fi
  if ! vault_resolve "$vault"; then
    fail provider "key vault" "UMBRA Key Vault not found - deploy first (./umbra.sh deploy) or pass --vault / set UMBRA_KEYVAULT_NAME"
    umbra_finish
  fi
  info provider "key vault" "$UMBRA_VAULT (from $UMBRA_VAULT_SOURCE)"

  local envname key=""
  envname=$(provider_key_env "$provider")
  if [[ -n "${!envname:-}" ]]; then
    key=${!envname}
    info provider "api key" "read from \$$envname"
  elif [[ -t 0 && -r /dev/tty ]]; then
    read -r -s -p "Enter the $provider API key (input hidden): " key < /dev/tty
    echo >&2
  fi
  if [[ -z "$key" ]]; then
    warn provider "api key" "no key provided - set \$$envname or run interactively; secrets left unchanged"
    umbra_finish
  fi
  for s in "${secrets[@]}"; do
    if kv_secret_get "$UMBRA_VAULT" "$s" && [[ "$UMBRA_SECRET" == "$key" ]]; then
      pass provider "secret $s" "unchanged in $UMBRA_VAULT ($(mask_secret "$key"))"
      continue
    fi
    umbra_tmp_file secret
    printf '%s' "$key" > "$UMBRA_TMP"
    if az_run keyvault secret set --vault-name "$UMBRA_VAULT" --name "$s" --file "$UMBRA_TMP" --encoding utf-8 --query id -o tsv; then
      pass provider "secret $s" "stored in $UMBRA_VAULT ($(mask_secret "$key"))"
    else
      fail provider "secret $s" "could not write the secret to $UMBRA_VAULT: $(az_err_summary)"
    fi
    rm -f "$UMBRA_TMP"
  done
  key=""
  umbra_finish
}

main "$@"
