#!/usr/bin/env bash
# umbra clean traces - deletes the captured traffic (umbra-capture/v1 blobs written by the Shadow Dispatcher) so the
# next ./umbra.sh evaluate starts from a clean set of captures; --local also removes the downloaded copies.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh clean traces [--prefix <prefix>] [--local] [--yes] [--dry-run] [--config <file>] [--output table|json]

Deletes the captures (traces) the Shadow Dispatcher wrote, so the next ./umbra.sh evaluate starts from scratch.
  1. Counts the capture blobs: az storage blob list --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
     --container-name $UMBRA_RESULTS_CONTAINER --prefix <prefix> --num-results '*' --query 'length(@)' -o tsv
  2. Asks for confirmation (type the environment name) unless --yes
  3. az storage blob delete-batch --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
     --source $UMBRA_RESULTS_CONTAINER --pattern '<prefix>*'
  4. --local: also removes the downloaded copies in .umbra/captures/
Values come from .umbra/env (./umbra.sh env). Only capture.results_store blob is supported. Stop the traffic and
let the dispatcher drain Event Hubs first: events still queued are written again after the clean. Application
Insights telemetry and the reports in results/<run-id> are never deleted.

Flags
  --prefix <prefix>   Blob name prefix to delete (default captures/, e.g. captures/2026/12/)
  --local             Also remove the downloaded captures in .umbra/captures/
  --yes               Do not ask for confirmation (required when not running in a terminal)
  --dry-run           Print the commands without running them
  --config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>      table | json
  --no-color          Disable colours
  --help              This help

Exit codes: 0 cleaned (or nothing to clean), 1 failed / not confirmed, 2 prerequisites missing
EOF
}

main() {
  local prefix="captures/" local_too=0 yes=0 dry=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --prefix) need_value "$@"; prefix=$2; shift 2 ;;
      --local) local_too=1; shift ;;
      --yes|-y) yes=1; shift ;;
      --dry-run) dry=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  [[ "$prefix" != *[*?[]* ]] || die_usage "--prefix is a literal blob name prefix (no '*', '?' or '[')"
  umbra_setup "clean traces"
  cfg_load
  section "Clean traces"
  local store
  store=$(cfg_get capture.results_store blob)
  [[ "$store" == "blob" ]] || prereq_fail "results store" "capture.results_store is $store - clean traces only deletes blob captures"
  load_env_file || true
  local account=${UMBRA_RESULTS_ACCOUNT:-} container=${UMBRA_RESULTS_CONTAINER:-captures}
  [[ -n "$account" ]] || prereq_fail "env" "UMBRA_RESULTS_ACCOUNT not set - run ./umbra.sh env"
  local target="$account/$container/$prefix"
  info clean "target" "$target*"

  local localdir="$UMBRA_STATE_DIR/captures" nlocal=0
  if (( local_too )) && [[ -d "$localdir" ]]; then
    nlocal=$(find "$localdir" -type f | wc -l | tr -d ' ')
  fi
  local -a list_cmd=(az storage blob list --auth-mode login --account-name "$account" --container-name "$container"
    --prefix "$prefix" --num-results '*' --query 'length(@)' -o tsv)
  local -a del=(az storage blob delete-batch --auth-mode login --account-name "$account" --source "$container"
    --pattern "$prefix*")

  if (( dry )); then
    info clean "list" "$(cmd_string "${list_cmd[@]}")"
    info clean "delete" "$(cmd_string "${del[@]}")"
    (( local_too )) && info clean "local captures" "would remove $nlocal file(s) from $localdir"
    info clean "dry run" "nothing was executed"
    umbra_finish
  fi

  require_az
  if ! az_run "${list_cmd[@]:1}"; then
    fail clean "list" "az storage blob list failed: $(az_err_summary)"
    umbra_finish
  fi
  local nblob
  nblob=$(trim "${AZ_OUT%$'\n'}")
  if ! is_int "$nblob"; then
    fail clean "list" "unexpected blob count from az storage blob list: '$nblob'"
    umbra_finish
  fi
  if (( nblob == 0 )); then
    info clean "captures" "no capture blob under $target - nothing to delete"
  else
    info clean "captures" "$nblob capture blob(s) under $target"
  fi
  (( local_too )) && info clean "local captures" "$nlocal file(s) in $localdir"
  if (( nblob == 0 && nlocal == 0 )); then
    umbra_finish
  fi

  local envname
  envname=$(cfg_get umbra.environment dev)
  if (( ! yes )); then
    if [[ -t 0 ]]; then
      _flush_tables
      local ans=""
      read -r -p "Type the environment name '$envname' to delete $nblob capture blob(s) and $nlocal local file(s): " ans
      if [[ "$ans" != "$envname" ]]; then
        fail clean "confirm" "not confirmed - nothing deleted"
        umbra_finish
      fi
    else
      fail clean "confirm" "not running in a terminal - pass --yes to delete"
      umbra_finish
    fi
  fi

  if (( nblob > 0 )); then
    if az_run "${del[@]:1}" -o none; then
      pass clean "delete" "$nblob capture blob(s) deleted from $target*"
    else
      fail clean "delete" "az storage blob delete-batch failed: $(az_err_summary)"
      umbra_finish
    fi
  fi
  if (( nlocal > 0 )); then
    rm -rf "$localdir"
    pass clean "local captures" "removed $nlocal file(s) from $localdir"
  fi
  info clean "next" "events still queued in Event Hubs are captured again; Application Insights telemetry is kept"
  umbra_finish
}

main "$@"
