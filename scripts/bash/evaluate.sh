#!/usr/bin/env bash
# umbra evaluate - downloads the captures from blob storage (az storage blob download-batch --auth-mode login)
# and runs the UMBRA evaluator (Python or .NET) to produce results.json + scoreboard.html; --publish uploads the
# scoreboard to the static website ($web).
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh evaluate [--lang python|dotnet] [--run-id <id>] [--input <file.jsonl|dir|blob>] [--pattern <glob>]
                           [--rubric <file>] [--mock-judge] [--publish] [--dry-run] [--config <file>] [--output table|json]

  1. --input blob (default): az storage blob download-batch --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
     --source $UMBRA_RESULTS_CONTAINER [--pattern <glob>] --destination .umbra/captures/<run-id>/
  2. python: PYTHONPATH=evaluator/python/src python -m umbra_evaluator run --config <cfg> --input <captures>
             --out results/<run-id> --run-id <run-id> [--rubric <file>] [--mock-judge] [--monthly-requests <n>]
     dotnet: dotnet run --project evaluator/dotnet/src/Umbra.Evaluator.Cli -- run <same arguments>
  3. --publish: az storage blob upload --auth-mode login --container-name '$web' (runs/<run-id>/index.html and
     index.html) to the scoreboard static website account $UMBRA_SCOREBOARD_ACCOUNT
     (Terraform output scoreboard_storage_account).
Values come from .umbra/env (./umbra.sh env). The output directory is evaluation.output_dir (default results).

Flags
  --lang <lang>       python | dotnet (default: python when available, else dotnet)
  --run-id <id>       Run id (default UTC yyyyMMdd-HHmmss)
  --input <src>       blob (default), a captures .jsonl file or a directory
  --pattern <glob>    Blob name pattern for download-batch (e.g. "2026/12/11/*")
  --rubric <file>     Rubric override (default judge.rubric)
  --mock-judge        Deterministic mock judge (no LLM calls)
  --publish           Upload scoreboard.html to the static website
  --dry-run           Print the commands without running them
  --config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>      table | json
  --no-color          Disable colours
  --help              This help

Exit codes: 0 evaluated, 1 download / evaluator / publish failed, 2 prerequisites missing
EOF
}

main() {
  local lang="" rid="" input="blob" pattern="" rubric="" mock=0 publish=0 dry=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --lang) need_value "$@"; lang=${2,,}; shift 2 ;;
      --run-id) need_value "$@"; rid=$2; shift 2 ;;
      --input) need_value "$@"; input=$2; shift 2 ;;
      --pattern) need_value "$@"; pattern=$2; shift 2 ;;
      --rubric) need_value "$@"; rubric=$2; shift 2 ;;
      --mock-judge) mock=1; shift ;;
      --publish) publish=1; shift ;;
      --dry-run) dry=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  [[ -z "$lang" || "$lang" == "python" || "$lang" == "dotnet" ]] || die_usage "--lang must be python or dotnet"
  [[ -z "$rid" ]] && rid=$(date -u +%Y%m%d-%H%M%S)
  [[ "$rid" =~ ^[A-Za-z0-9._-]+$ ]] || die_usage "--run-id may only contain letters, digits, '.', '_' and '-'"
  umbra_setup "evaluate"
  cfg_load
  section "Evaluate run $rid"
  load_env_file || true
  local outdir
  outdir=$(cfg_get evaluation.output_dir results)
  [[ "$outdir" != /* ]] && outdir="$UMBRA_ROOT/$outdir"
  outdir="$outdir/$rid"

  # 1. captures -------------------------------------------------------------------------------------------------------
  if [[ "$input" == "blob" ]]; then
    local account=${UMBRA_RESULTS_ACCOUNT:-} container=${UMBRA_RESULTS_CONTAINER:-captures}
    local dest="$UMBRA_STATE_DIR/captures/$rid"
    [[ -n "$account" ]] || prereq_fail "env" "UMBRA_RESULTS_ACCOUNT not set - run ./umbra.sh env (or pass --input <file>)"
    local -a dl=(az storage blob download-batch --auth-mode login --account-name "$account" --source "$container" --destination "$dest")
    [[ -n "$pattern" ]] && dl+=(--pattern "$pattern")
    if (( dry )); then
      info evaluate "download" "$(cmd_string "${dl[@]}")"
    else
      require_az
      mkdir -p "$dest"
      if az_run "${dl[@]:1}" -o none; then
        local cnt
        cnt=$(find "$dest" -type f | wc -l | tr -d ' ')
        if (( cnt == 0 )); then
          fail evaluate "download" "no capture found in $account/$container${pattern:+ ($pattern)}"
          umbra_finish
        fi
        pass evaluate "download" "$cnt file(s) from $account/$container to $dest"
      else
        fail evaluate "download" "az storage blob download-batch failed: $(az_err_summary)"
        umbra_finish
      fi
    fi
    input=$dest
  else
    input=$(abs_path "$input")
    if [[ ! -e "$input" ]] && (( ! dry )); then prereq_fail "input" "captures not found: $input"; fi
  fi

  # 2. evaluator --------------------------------------------------------------------------------------------------------
  if ! pick_runtime "$lang"; then
    if (( dry )); then UMBRA_LANG=${lang:-python}; UMBRA_PY=python3; else prereq_fail "runtime" "${lang:-python or dotnet} not found on PATH"; fi
  fi
  component_cmd evaluator
  local -a cmd=("${COMPONENT_CMD[@]}" run --config "$UMBRA_CONFIG_PATH" --input "$input" --out "$outdir" --run-id "$rid")
  [[ -n "$rubric" ]] && cmd+=(--rubric "$(abs_path "$rubric")")
  (( mock )) && cmd+=(--mock-judge)
  monthly_requests_arg
  cmd+=("${MONTHLY_ARGS[@]}")
  if (( dry )); then
    info evaluate "evaluator" "$(cmd_string "${cmd[@]}")"
  else
    info evaluate "command" "$(cmd_string "${cmd[@]}")"
    if run_cmd "${cmd[@]}"; then
      pass evaluate "evaluator" "$UMBRA_LANG evaluator wrote $outdir"
      [[ -f "$outdir/scoreboard.html" ]] && info evaluate "scoreboard" "$outdir/scoreboard.html"
    else
      fail evaluate "evaluator" "$UMBRA_LANG evaluator failed"
      umbra_finish
    fi
  fi

  # 3. publish ------------------------------------------------------------------------------------------------------------
  if (( publish )); then
    local acc=${UMBRA_SCOREBOARD_ACCOUNT:-} name
    [[ -n "$acc" ]] || prereq_fail "env" "UMBRA_SCOREBOARD_ACCOUNT (Terraform output scoreboard_storage_account) not set - run ./umbra.sh env"
    for name in "runs/$rid/index.html" "index.html"; do
      local -a up=(az storage blob upload --auth-mode login --account-name "$acc" --container-name '$web' --name "$name"
        --file "$outdir/scoreboard.html" --overwrite --content-type text/html)
      if (( dry )); then
        info evaluate "publish" "$(cmd_string "${up[@]}")"
      elif [[ ! -f "$outdir/scoreboard.html" ]]; then
        fail evaluate "publish" "$outdir/scoreboard.html not found"
        break
      else
        require_az
        if az_run "${up[@]:1}" -o none; then
          local site=${UMBRA_SCOREBOARD_URL:-https://$acc.z*.web.core.windows.net}
          pass evaluate "publish" "$name -> ${site%/}/$name"
        else
          fail evaluate "publish" "upload of $name failed: $(az_err_summary)"
        fi
      fi
    done
  fi
  (( dry )) && info evaluate "dry run" "nothing was executed"
  umbra_finish
}

main "$@"
