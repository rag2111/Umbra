#!/usr/bin/env bash
# UMBRA operator CLI (Bash). Dispatches to scripts/bash/<command>.sh - every script also runs on its own.
# PowerShell twin: ./umbra.ps1 (same commands, same flags, same output).
set -o pipefail

UMBRA_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export UMBRA_ROOT
SCRIPTS="$UMBRA_ROOT/scripts/bash"
UMBRA_VERSION="1.0.0"

usage() {
  cat <<'EOF'
UMBRA - shadow-test open-weight models on your real AI traffic (operator CLI)

Usage: ./umbra.sh <command> [subcommand] [flags]

Readiness
  preflight                      Run every check below and print a READY / NOT READY verdict (+ JSON report)
  check permissions              Signed-in identity, subscription, RBAC on target scopes, resource providers
  check apim                     API Management: SKU, platform, VNet, identity, APIs, backends, loggers
  check foundry                  Foundry account: kind, endpoint, auth, deployments vs configuration
  check quota                    Region quota per pool and model catalog (requested vs free capacity)
  check provider                 Fireworks / Baseten / self-hosted: features, Marketplace, Key Vault key, endpoint
  config validate                Structural validation of config/umbra.config.yaml

Providers and candidates
  provider register              Register RPs / Fireworks.EnableDeploy, accept Marketplace terms, store API key
  provider models                List models available from a provider (+ Fireworks-on-Foundry catalog/quota)
  candidates list|add|remove|test  Manage candidates in the config, send a test chat completion
  pricing update                 Write official Azure prices of the Foundry models (production, candidates, judge) into the config

Lifecycle
  deploy                         terraform init / plan / apply (runs preflight first)
  env                            Write .umbra/env and .umbra/env.ps1 from Terraform outputs
  smoke                          Replay the dataset through the deployed APIM (emulator)
  evaluate                       Download captures and run the evaluator (scoreboard)
  clean traces                   Delete the captured traffic (capture blobs) to start a clean analysis
  demo --dry-run                 Emulator dry-run + evaluator with mock judge, no Azure at all
  policy render                  Render the APIM policy XML to paste into an existing APIM
  destroy                        terraform destroy (UMBRA-created resources only)
  version | help

Common flags (every command)
  --config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>      table (default) | json
  --no-color          Disable colours (NO_COLOR is honoured too; colours are off when not a TTY)
  --help              Command help

Exit codes: 0 OK (warnings allowed) | 1 at least one FAIL | 2 prerequisites missing or invalid usage

Examples
  ./umbra.sh preflight
  ./umbra.sh check foundry --name my-foundry --rg rg-ai-prod
  ./umbra.sh provider register --provider fireworks
  ./umbra.sh provider models --provider baseten --region northeurope
  ./umbra.sh demo --dry-run
EOF
}

run() {
  local script="$SCRIPTS/$1"
  shift
  if [[ ! -f "$script" ]]; then
    echo "error: missing script $script" >&2
    exit 2
  fi
  exec bash "$script" "$@"
}

sub_usage() {
  echo "Usage: ./umbra.sh $1 <$2> [flags]   (run ./umbra.sh $1 <subcommand> --help)" >&2
  exit 2
}

cmd=${1:-help}
[[ $# -gt 0 ]] && shift

case "$cmd" in
  help|-h|--help) usage; exit 0 ;;
  version|-v|--version) echo "umbra $UMBRA_VERSION (bash)"; exit 0 ;;
  preflight) run preflight.sh "$@" ;;
  check)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      permissions|apim|foundry|quota|provider) run "check-$sub.sh" "$@" ;;
      -h|--help|"") sub_usage check "permissions|apim|foundry|quota|provider" ;;
      *) echo "error: unknown check '$sub'" >&2; sub_usage check "permissions|apim|foundry|quota|provider" ;;
    esac ;;
  provider)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      register|models) run "provider-$sub.sh" "$@" ;;
      *) sub_usage provider "register|models" ;;
    esac ;;
  candidates|candidate)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      list|add|remove|test) run candidates.sh "$sub" "$@" ;;
      -h|--help) run candidates.sh --help ;;
      *) sub_usage candidates "list|add|remove|test" ;;
    esac ;;
  config)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      validate) run config-validate.sh "$@" ;;
      *) sub_usage config "validate" ;;
    esac ;;
  pricing)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      update) run pricing-update.sh update "$@" ;;
      *) sub_usage pricing "update" ;;
    esac ;;
  policy)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      render) run policy-render.sh "$@" ;;
      *) sub_usage policy "render" ;;
    esac ;;
  clean)
    sub=${1:-}; [[ $# -gt 0 ]] && shift
    case "$sub" in
      traces) run clean-traces.sh "$@" ;;
      *) sub_usage clean "traces" ;;
    esac ;;
  deploy|env|smoke|evaluate|demo|destroy) run "$cmd.sh" "$@" ;;
  *)
    echo "error: unknown command '$cmd'" >&2
    usage >&2
    exit 2 ;;
esac
