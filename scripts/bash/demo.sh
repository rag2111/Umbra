#!/usr/bin/env bash
# umbra demo - end-to-end demo. --dry-run: emulator dry-run (simulated production + candidates, no Azure) ->
# evaluator with the mock judge -> scoreboard (reference local-dry-run.sh). Without --dry-run: smoke + evaluate
# against the deployed environment (reference run-demo.sh).
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh demo --dry-run [--lang python|dotnet] [--dataset <file.jsonl>] [--run-id <id>] [--limit <n>]
       ./umbra.sh demo [--lang python|dotnet] [--concurrency 4] [--repeat 1] [--limit <n>]

--dry-run (no Azure at all):
  1. python -m umbra_emulator dry-run --config <cfg> --dataset <file> --out .umbra/captures/<run-id>/captures.jsonl
  2. python -m umbra_evaluator run --config <cfg> --input <captures> --dataset <file> --out results/<run-id>
     --run-id <run-id> --mock-judge [--monthly-requests <evaluation.monthly_requests when numeric>]
  (PYTHONPATH emulator/python/src and evaluator/python/src)
  (.NET: dotnet run --project emulator/dotnet/src/Umbra.Emulator -- ... / evaluator/dotnet/src/Umbra.Evaluator.Cli -- ...)
  The simulated latency / quality come from the dry_run blocks of the configuration.
Without --dry-run: ./umbra.sh smoke, then ./umbra.sh evaluate (captures downloaded from blob storage).

Flags
  --dry-run            Local, Azure-free pipeline test
  --lang <lang>        python | dotnet (default: python when available, else dotnet)
  --dataset <file>     Dataset (default datasets/contoso-customer-support/cases.jsonl)
  --run-id <id>        Run id (default dryrun-<UTC yyyyMMdd-HHmmss> / UTC yyyyMMdd-HHmmss)
  --limit <n>          Only the first <n> cases
  --concurrency <n>    Forwarded to smoke (live demo)
  --repeat <n>         Forwarded to smoke (live demo)
  --config <file>      Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>       table | json
  --no-color           Disable colours
  --help               This help

Exit codes: 0 scoreboard produced, 1 a step failed, 2 runtime / dataset missing
EOF
}

main() {
  local dry=0 lang="" dataset="" rid="" limit="" conc="" repeat=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --lang) need_value "$@"; lang=${2,,}; shift 2 ;;
      --dataset) need_value "$@"; dataset=$2; shift 2 ;;
      --run-id) need_value "$@"; rid=$2; shift 2 ;;
      --limit) need_value "$@"; limit=$2; shift 2 ;;
      --concurrency) need_value "$@"; conc=$2; shift 2 ;;
      --repeat) need_value "$@"; repeat=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  [[ -z "$lang" || "$lang" == "python" || "$lang" == "dotnet" ]] || die_usage "--lang must be python or dotnet"
  [[ -z "$limit" ]] || is_int "$limit" || die_usage "--limit must be an integer"
  umbra_setup "demo"
  cfg_load
  local here
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

  if (( ! dry )); then
    section "Live demo"
    local -a common=(--config "$UMBRA_CONFIG_PATH")
    [[ -n "$lang" ]] && common+=(--lang "$lang")
    local -a sargs=("${common[@]}")
    [[ -n "$conc" ]] && sargs+=(--concurrency "$conc")
    [[ -n "$repeat" ]] && sargs+=(--repeat "$repeat")
    [[ -n "$limit" ]] && sargs+=(--limit "$limit")
    run_cmd bash "$here/smoke.sh" "${sargs[@]}"
    local rc=$?
    (( rc == 2 )) && prereq_fail "smoke" "smoke prerequisites missing (see above)"
    (( rc != 0 )) && { fail demo "smoke" "smoke failed"; umbra_finish; }
    pass demo "smoke" "dataset replayed through APIM"
    local -a eargs=("${common[@]}")
    [[ -n "$rid" ]] && eargs+=(--run-id "$rid")
    run_cmd bash "$here/evaluate.sh" "${eargs[@]}"
    rc=$?
    (( rc == 2 )) && prereq_fail "evaluate" "evaluate prerequisites missing (see above)"
    if (( rc == 0 )); then pass demo "evaluate" "scoreboard produced"; else fail demo "evaluate" "evaluate failed"; fi
    umbra_finish
  fi

  [[ -z "$rid" ]] && rid="dryrun-$(date -u +%Y%m%d-%H%M%S)"
  [[ -z "$dataset" ]] && dataset="$UMBRA_ROOT/datasets/contoso-customer-support/cases.jsonl"
  dataset=$(abs_path "$dataset")
  section "Dry-run demo $rid (no Azure)"
  [[ -f "$dataset" ]] || prereq_fail "dataset" "dataset not found: $dataset"
  pick_runtime "$lang" || prereq_fail "runtime" "${lang:-python or dotnet} not found on PATH"
  local capdir="$UMBRA_STATE_DIR/captures/$rid" outdir
  local captures="$capdir/captures.jsonl"
  outdir=$(cfg_get evaluation.output_dir results)
  [[ "$outdir" != /* ]] && outdir="$UMBRA_ROOT/$outdir"
  outdir="$outdir/$rid"
  mkdir -p "$capdir"

  component_cmd emulator
  local -a emu=("${COMPONENT_CMD[@]}" dry-run --config "$UMBRA_CONFIG_PATH" --dataset "$dataset" --out "$captures")
  [[ -n "$limit" ]] && emu+=(--limit "$limit")
  info demo "emulator" "$(cmd_string "${emu[@]}")"
  if ! run_cmd "${emu[@]}"; then
    fail demo "emulator" "$UMBRA_LANG emulator dry-run failed"
    umbra_finish
  fi
  if [[ ! -s "$captures" ]]; then
    fail demo "emulator" "no captures written to $captures"
    umbra_finish
  fi
  pass demo "emulator" "$(wc -l < "$captures" | tr -d ' ') capture record(s) in $captures"

  component_cmd evaluator
  monthly_requests_arg
  local -a ev=("${COMPONENT_CMD[@]}" run --config "$UMBRA_CONFIG_PATH" --input "$captures" --dataset "$dataset" --out "$outdir"
    --run-id "$rid" --mock-judge "${MONTHLY_ARGS[@]}")
  info demo "evaluator" "$(cmd_string "${ev[@]}")"
  if ! run_cmd "${ev[@]}"; then
    fail demo "evaluator" "$UMBRA_LANG evaluator failed"
    umbra_finish
  fi
  pass demo "evaluator" "results in $outdir"
  if [[ -f "$outdir/scoreboard.html" && -f "$outdir/results.json" ]]; then
    pass demo "scoreboard" "$outdir/scoreboard.html"
  else
    warn demo "scoreboard" "evaluator finished but $outdir/scoreboard.html or results.json was not found"
  fi
  umbra_finish
}

main "$@"
