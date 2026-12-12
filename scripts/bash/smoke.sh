#!/usr/bin/env bash
# umbra smoke - replays the dataset through the deployed APIM with the UMBRA emulator (Python or .NET), so the
# production calls are shadowed to every candidate. The script itself stays az + shell; it only launches the
# emulator executable.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh smoke [--concurrency 4] [--repeat 1] [--limit <n>] [--lang python|dotnet]
                        [--token-limit-param max_tokens|max_completion_tokens]
                        [--dataset <file.jsonl>] [--config <file>] [--output table|json]

Loads .umbra/env (./umbra.sh env) and runs the emulator against $UMBRA_ENDPOINT (Terraform output umbra_api_base_url):
  python:  PYTHONPATH=emulator/python/src python -m umbra_emulator run --config <cfg> --endpoint <url> --dataset <file>
           --api-key-env UMBRA_APIM_KEY --concurrency <n> --repeat <n> --token-limit-param <p> [--limit <n>]
  dotnet:  dotnet run --project emulator/dotnet/src/Umbra.Emulator -- run <same arguments>
The APIM subscription key (umbra-clients subscription) reaches the emulator through the environment variable
UMBRA_APIM_KEY (--api-key-env UMBRA_APIM_KEY), never on the command line. Python is used when available, .NET otherwise (--lang forces one).

Flags
  --concurrency <n>   Parallel requests (default 4)
  --repeat <n>        Replays of the dataset (default 1)
  --limit <n>         Only the first <n> cases
  --lang <lang>       python | dotnet
  --token-limit-param <p>  max_tokens | max_completion_tokens (default max_completion_tokens for a foundry
                      production, required by GPT-5 / o-series; max_tokens for external)
  --dataset <file>    Dataset (default datasets/contoso-customer-support/cases.jsonl)
  --config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>      table | json
  --no-color          Disable colours
  --help              This help

Exit codes: 0 emulator succeeded, 1 emulator failed, 2 .umbra/env / runtime missing
EOF
}

main() {
  local conc=4 repeat=1 limit="" lang="" dataset="" token_param=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --concurrency) need_value "$@"; conc=$2; shift 2 ;;
      --repeat) need_value "$@"; repeat=$2; shift 2 ;;
      --limit) need_value "$@"; limit=$2; shift 2 ;;
      --lang) need_value "$@"; lang=${2,,}; shift 2 ;;
      --dataset) need_value "$@"; dataset=$2; shift 2 ;;
      --token-limit-param) need_value "$@"; token_param=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  local v
  for v in "$conc" "$repeat" ${limit:+"$limit"}; do is_int "$v" || die_usage "--concurrency, --repeat and --limit must be integers"; done
  [[ -z "$lang" || "$lang" == "python" || "$lang" == "dotnet" ]] || die_usage "--lang must be python or dotnet"
  [[ -z "$token_param" || "$token_param" == "max_tokens" || "$token_param" == "max_completion_tokens" ]] ||
    die_usage "--token-limit-param must be max_tokens or max_completion_tokens"
  umbra_setup "smoke"
  cfg_load
  # Azure OpenAI accepts max_completion_tokens for every current model (GPT-5 / o-series reject max_tokens); the
  # shadow fragment rewrites it to max_tokens for the candidates.
  if [[ -z "$token_param" ]]; then
    [[ "$(cfg_get production.type foundry)" == "foundry" ]] && token_param=max_completion_tokens || token_param=max_tokens
  fi
  [[ -z "$dataset" ]] && dataset="$UMBRA_ROOT/datasets/contoso-customer-support/cases.jsonl"
  dataset=$(abs_path "$dataset")
  section "Smoke test through APIM"
  load_env_file || prereq_fail "env" "$UMBRA_STATE_DIR/env not found - run ./umbra.sh env (after ./umbra.sh deploy)"
  [[ -n "${UMBRA_GATEWAY_URL:-}" ]] || prereq_fail "env" "UMBRA_GATEWAY_URL is empty in $UMBRA_STATE_DIR/env"
  [[ -f "$dataset" ]] || prereq_fail "dataset" "dataset not found: $dataset"
  pick_runtime "$lang" || prereq_fail "runtime" "${lang:-python or dotnet} not found on PATH"
  export UMBRA_APIM_KEY UMBRA_GATEWAY_URL UMBRA_API_PATH
  local endpoint=${UMBRA_ENDPOINT:-${UMBRA_GATEWAY_URL%/}/${UMBRA_API_PATH:-$(cfg_get apim.api_path umbra/openai)}}
  component_cmd emulator
  local -a cmd=("${COMPONENT_CMD[@]}" run --config "$UMBRA_CONFIG_PATH" --endpoint "$endpoint" --dataset "$dataset"
    --api-key-env UMBRA_APIM_KEY --concurrency "$conc" --repeat "$repeat" --token-limit-param "$token_param")
  [[ -n "$limit" ]] && cmd+=(--limit "$limit")
  info smoke "command" "$(cmd_string "${cmd[@]}")"
  if run_cmd "${cmd[@]}"; then
    pass smoke "emulator" "$UMBRA_LANG emulator replayed $(basename "$dataset") against $endpoint"
    info smoke "next steps" "wait for the Shadow Dispatcher, then: ./umbra.sh evaluate --lang $UMBRA_LANG"
  else
    fail smoke "emulator" "$UMBRA_LANG emulator failed against $endpoint"
  fi
  umbra_finish
}

main "$@"
