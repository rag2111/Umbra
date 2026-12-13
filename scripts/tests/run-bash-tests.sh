#!/usr/bin/env bash
# UMBRA operator CLI - Bash test suite. Runs fully offline: a fake `az` (scripts/tests/fixtures/bin/az) answers
# from canned fixtures, so no Azure subscription, network, jq or Python is needed.
#
#   bash scripts/tests/run-bash-tests.sh            # all tests
#   KEEP_TEST_OUTPUT=1 bash scripts/tests/run-bash-tests.sh   # keep scripts/tests/.out for inspection
#
# The stub is put first on PATH. When the checkout lives on a filesystem that does not allow executing files
# (noexec mounts), `az` is provided as an exported Bash function that runs the stub with bash instead.
set -o pipefail

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$TESTS_DIR/../.." && pwd)
FIX="$TESTS_DIR/fixtures"
OUT="$TESTS_DIR/.out"
UMBRA="$ROOT/umbra.sh"

rm -rf "$OUT"
mkdir -p "$OUT"
export UMBRA_STATE_DIR="$OUT/state" UMBRA_REPORTS_DIR="$OUT/reports" UMBRA_TODAY=2026-06-01 NO_COLOR=1
export AZ_STUB_LOG="$OUT/az-calls.log"
unset UMBRA_CONFIG UMBRA_KEYVAULT_NAME FIREWORKS_API_KEY BASETEN_API_KEY EXTERNAL_API_KEY FIREWORKS_ACCOUNT_ID AZ_STUB_SCENARIO TF_STUB_STATE

ORIG_PATH=$PATH
if "$FIX/bin/az" --stub-probe >/dev/null 2>&1 || [[ $? -eq 3 ]]; then
  export PATH="$FIX/bin:$PATH"
  STUB_MODE="PATH"
else
  eval "az() { bash '$FIX/bin/az' \"\$@\"; }"
  export -f az
  STUB_MODE="exported function (filesystem does not allow exec)"
fi

PASSED=0; FAILED=0; N=0
declare -a FAILURES=()

ok()   { PASSED=$((PASSED + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAILED=$((FAILED + 1)); FAILURES+=("$1"); printf '  FAIL %s\n' "$1"; [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; }

# t <name> <expected exit> <command...>  -> output in $LOG
t() {
  local name=$1 want=$2 rc
  shift 2
  N=$((N + 1))
  LOG="$OUT/t$N.log"
  "$@" > "$LOG" 2>&1
  rc=$?
  if [[ "$rc" == "$want" ]]; then ok "$name (exit $rc)"; else bad "$name" "expected exit $want, got $rc - see $LOG"; tail -5 "$LOG" | sed 's/^/       | /'; fi
}

has()    { if grep -qF -- "$2" "$LOG"; then ok "$1"; else bad "$1" "missing '$2' in $LOG"; fi; }
hasre()  { if grep -qE -- "$2" "$LOG"; then ok "$1"; else bad "$1" "no match for /$2/ in $LOG"; fi; }
hasnot() { if grep -qF -- "$2" "$LOG"; then bad "$1" "unexpected '$2' in $LOG"; else ok "$1"; fi; }

json_ok() {  # json_ok <name> <file>: python/jq when available, structural grep otherwise
  local f=$2
  if command -v python3 >/dev/null 2>&1; then
    if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null; then ok "$1"; else bad "$1" "invalid JSON: $f"; fi
  elif command -v jq >/dev/null 2>&1; then
    if jq -e . "$f" >/dev/null 2>&1; then ok "$1"; else bad "$1" "invalid JSON: $f"; fi
  else
    local o c
    o=$(tr -cd '{' < "$f" | wc -c); c=$(tr -cd '}' < "$f" | wc -c)
    if [[ "$o" == "$c" ]] && grep -q '"checks": \[' "$f"; then ok "$1"; else bad "$1" "unbalanced JSON: $f"; fi
  fi
}

echo "UMBRA Bash tests (az stub via $STUB_MODE)"

# ---------------------------------------------------------------------------------------------------------------
echo "* syntax (bash -n)"
for f in "$ROOT/umbra.sh" "$ROOT"/scripts/bash/*.sh "$ROOT/scripts/bash/lib/common.sh" "$FIX/bin/az" "$TESTS_DIR"/*.sh; do
  if bash -n "$f" 2>"$OUT/syntax.err"; then ok "bash -n ${f#"$ROOT"/}"; else bad "bash -n ${f#"$ROOT"/}" "$(cat "$OUT/syntax.err")"; fi
done

# ---------------------------------------------------------------------------------------------------------------
echo "* --help for every command"
while IFS= read -r c; do
  # shellcheck disable=SC2086
  t "help: $c" 0 bash "$UMBRA" $c --help
  hasre "help text: $c" "^Usage: "
done <<'EOF'
preflight
check permissions
check apim
check foundry
check quota
check provider
provider register
provider models
candidates list
deploy
env
smoke
evaluate
demo
destroy
clean traces
config validate
policy render
pricing update
EOF
t "umbra help" 0 bash "$UMBRA" help
has "umbra help lists commands" "provider register"
t "umbra version" 0 bash "$UMBRA" version
has "version string" "umbra "
t "script runs standalone (check-apim.sh --help)" 0 bash "$ROOT/scripts/bash/check-apim.sh" --help
t "unknown command" 2 bash "$UMBRA" frobnicate
t "unknown flag" 2 bash "$UMBRA" check apim --bogus
t "--flag=value form accepted" 0 bash "$UMBRA" config validate --output=table

# ---------------------------------------------------------------------------------------------------------------
echo "* YAML parser and JSON extractor"
cat > "$OUT/edge.yaml" <<'EOF'
a:
  b: "x # not a comment"   # comment
  'c d': 'it''s'
  e: [1, "two, three", {f: g, h: [i, j]}]
list:
- x
- y: 1
  z:
    - p
    - q: r
      s: t
url: https://a.b/c?d=e#frag
EOF
cat > "$OUT/yaml.sh" <<'EOF'
source "$1/scripts/bash/lib/common.sh"
yaml_load "$2" || { printf 'ERR %s\n' "${YAML_ERRORS[@]}"; exit 1; }
for k in "${CFG_KEYS[@]}"; do printf '%s=%s\n' "$k" "${CFG[$k]}"; done
printf 'json=%s\n' "$(cfg_to_json a.e)"
printf 'get=%s\n' "$(_json_get_bash '{"a":[{"b":"x\"y"},{"c":{"d":42,"e":null}}],"u":"\u00e9t\u00e9"}' a.1.c.d)"
printf 'str=%s\n' "$(_json_get_bash '{"a":[{"b":"x\"y\nz"}]}' a.0.b)"
printf 'uni=%s\n' "$(_json_get_bash '{"u":"\u00e9t\u00e9"}' u)"
printf 'obj=%s\n' "$(_json_get_bash '{"a":{"b":[1,2]}}' a)"
EOF
t "yaml subset parse" 0 bash "$OUT/yaml.sh" "$ROOT" "$OUT/edge.yaml"
has "quoted value keeps #" "a.b=x # not a comment"
has "single-quoted key/value" "a.c d=it's"
has "flow list with quoted comma" "a.e.1=two, three"
has "nested flow map in list" "a.e.2.h.1=j"
has "block list of maps" "list.1.z.1.s=t"
has "url with # kept" "url=https://a.b/c?d=e#frag"
has "subtree to JSON" 'json=[1,"two, three",{"f":"g","h":["i","j"]}]'
has "json_get number" "get=42"
has "json_get escaped string" 'str=x"y'
has "json_get unicode" "uni=été"
has "json_get object" 'obj={"b":[1,2]}'

# ---------------------------------------------------------------------------------------------------------------
echo "* config validate"
t "example config is valid" 0 bash "$UMBRA" config validate --config "$ROOT/config/umbra.config.example.yaml"
hasre "schema PASS" "^PASS +config +schema"
has "placeholder warning" "placeholder value '<baseten-model-id-or-slug>'"
t "default config is valid" 0 bash "$UMBRA" config validate --config "$ROOT/config/umbra.config.yaml"
cp "$ROOT/config/umbra.config.yaml" "$OUT/bad.yaml"
sed -i.bak -e 's/sampling_percent: 100/sampling_percent: 150/' -e 's/mode: existing/mode: sideways/' \
  -e 's/- id: bt-qwen/- id: fw-llama/' -e 's/sink: eventhub/sink: kafka/' -e 's/^  location: \([a-z0-9]*\)/  locaton: \1/' "$OUT/bad.yaml"
t "broken config is rejected" 1 bash "$UMBRA" config validate --config "$OUT/bad.yaml"
has "range check" "apim.shadow.sampling_percent"
has "enum check" "invalid value 'sideways'"
has "duplicate id" "duplicate candidate id 'fw-llama'"
has "sink enum" "invalid value 'kafka'"
has "unknown key" "umbra.locaton"
has "missing required key" "umbra.location"
t "missing config file -> exit 2" 2 bash "$UMBRA" config validate --config "$OUT/nope.yaml"
t "config validate --output json" 0 bash -c "bash '$UMBRA' config validate --output json > '$OUT/validate.json'"
json_ok "config validate JSON parses" "$OUT/validate.json"

# ---------------------------------------------------------------------------------------------------------------
echo "* prerequisites"
if env PATH="$ORIG_PATH" bash -c 'unset -f az; command -v az' >/dev/null 2>&1; then
  echo "  skip az-missing tests: a real az is installed on this machine"
else
  t "az missing -> exit 2" 2 env PATH="$ORIG_PATH" bash -c "unset -f az; bash '$UMBRA' check apim"
  has "az missing message" "Azure CLI (az) not found"
  t "preflight without az -> exit 2 + report" 2 env PATH="$ORIG_PATH" bash -c "unset -f az; bash '$UMBRA' preflight"
  has "preflight NOT READY without az" "Verdict: NOT READY"
fi
t "not logged in -> exit 2" 2 env AZ_STUB_SCENARIO=loggedout bash "$UMBRA" check foundry
has "az login hint" "az login"

# ---------------------------------------------------------------------------------------------------------------
echo "* checks against fixtures"
t "check permissions" 0 bash "$UMBRA" check permissions
hasre "deploy scope Owner" "^PASS +permissions +deploy scope +Owner"
has "providers table" "Microsoft.EventHub"
t "check apim" 0 bash "$UMBRA" check apim
hasre "apim identity" "^PASS +apim +identity"
has "apis table" "customer-llm"
t "check apim (mode new, missing) -> INFO will be created" 0 bash -c "sed -e 's/mode: existing/mode: new/' -e 's/name: apim-contoso/name: apim-brand-new/' '$ROOT/config/umbra.config.yaml' > '$OUT/new-apim.yaml' && bash '$UMBRA' check apim --config '$OUT/new-apim.yaml'"
hasre "will be created" "^INFO +apim +exists .*will be created"
hasre "name available" "^PASS +apim +name availability"
t "check foundry --name my-foundry --rg rg-ai-prod" 0 bash "$UMBRA" check foundry --name my-foundry --rg rg-ai-prod
hasre "production deployment" "^PASS +foundry +deployment gpt-4o-prod"
hasre "candidate deployment" "^PASS +foundry +deployment gpt-4.1-mini"
hasre "judge deployment" "^PASS +foundry +deployment gpt-4.1 "
has "capacity in TPM" "150 (150000 TPM)"
t "check foundry -o json" 0 bash -c "bash '$UMBRA' check foundry -n my-foundry -g rg-ai-prod -o json > '$OUT/foundry.json'"
json_ok "check foundry JSON parses" "$OUT/foundry.json"
t "check foundry unknown account -> FAIL" 1 bash "$UMBRA" check foundry --name ghost --rg rg-x
t "check quota --region swedencentral" 0 bash "$UMBRA" check quota --region swedencentral --filter gpt-4.1
has "quota table" "OpenAI.GlobalStandard.gpt-4.1-nano"
has "catalog table" "GlobalStandard 50/500"
for p in fireworks baseten external; do
  t "check provider --provider $p" 0 bash "$UMBRA" check provider --provider $p
done
LOG="$OUT/t$((N - 2)).log"; has "fireworks placeholder key -> WARN" "holds a placeholder (REPLACE_ME)"
LOG="$OUT/t$((N - 1)).log"; hasre "baseten endpoint reachable" "^PASS +provider +endpoint bt-qwen"
hasnot "key never printed" "bt-test-key-123456"

# ---------------------------------------------------------------------------------------------------------------
echo "* quota with requested capacity (create: true, the default)"
cp "$ROOT/config/umbra.config.yaml" "$OUT/quota.yaml"
t "add create:true candidate" 0 bash "$UMBRA" candidates add --config "$OUT/quota.yaml" --id nano --type foundry \
  --deployment gpt-4.1-nano-umbra --model-name gpt-4.1-nano --sku GlobalStandard --capacity 150 --input-price 0.1 --output-price 0.4
t "quota fits" 0 bash "$UMBRA" check quota --config "$OUT/quota.yaml" --region swedencentral --brief
hasre "pool PASS" "^PASS +quota +pool OpenAI.GlobalStandard.gpt-4.1-nano +requested 150 <= free 200"
t "foundry catalog check for create:true" 0 bash "$UMBRA" check foundry --config "$OUT/quota.yaml"
hasre "will be created" "^INFO +foundry +deployment gpt-4.1-nano-umbra"
hasre "catalog PASS" "^PASS +foundry +gpt-4.1-nano-umbra catalog"
has "EU data boundary warning" "may process data outside the EU Data Boundary"
sed -i.bak 's/capacity: 150/capacity: 300/' "$OUT/quota.yaml"
t "quota exceeded -> FAIL" 1 bash "$UMBRA" check quota --config "$OUT/quota.yaml" --region swedencentral --brief
hasre "pool FAIL" "^FAIL +quota +pool OpenAI.GlobalStandard.gpt-4.1-nano +requested 300 > free 200"
sed -i.bak 's/capacity: 300/capacity: 900/' "$OUT/quota.yaml"
t "capacity above catalog max -> FAIL" 1 bash "$UMBRA" check foundry --config "$OUT/quota.yaml"
has "capacity max" "requested capacity 900 exceeds the maximum 500"
sed -i.bak -e 's/capacity: 900/capacity: 10/' -e 's/model_name: gpt-4.1-nano$/model_name: gpt-35-turbo/' -e 's/sku: GlobalStandard/sku: Standard/' "$OUT/quota.yaml"
t "retired model -> FAIL" 1 bash "$UMBRA" check foundry --config "$OUT/quota.yaml"
has "retired" "retired on 2025-03-31"

# ---------------------------------------------------------------------------------------------------------------
echo "* preflight"
t "preflight (fixtures) READY" 0 bash "$UMBRA" preflight
has "verdict READY" "Verdict: READY"
has "summary table" "Preflight summary"
REPORT=$(ls -t "$OUT"/reports/preflight-*.json 2>/dev/null | head -1)
if [[ -n "$REPORT" ]]; then ok "report written ($(basename "$REPORT"))"; else bad "report written" "no reports/preflight-*.json"; fi
if [[ "$(basename "${REPORT:-x}")" =~ ^preflight-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}\.json$ ]]; then ok "report name format"; else bad "report name format" "$REPORT"; fi
json_ok "report is JSON" "$REPORT"
LOG=$REPORT
has "report verdict" '"verdict": "READY"'
has "report subscription" '"subscription": "Contoso Dev (00000000-0000-0000-0000-000000000000)"'
has "report checks" '"checks": ['
has "report tables" '"tables": ['
has "report has foundry area" '"area": "foundry"'
t "preflight noperm scenario -> NOT READY" 1 env AZ_STUB_SCENARIO=noperm bash "$UMBRA" preflight --no-report
has "verdict NOT READY" "Verdict: NOT READY"
hasre "missing role FAIL" "^FAIL +permissions +deploy scope"
hasre "provider FAIL" "^FAIL +permissions +rp Microsoft.EventHub"
t "preflight -o json" 0 bash -c "bash '$UMBRA' preflight --no-report -o json > '$OUT/preflight.json'"
json_ok "preflight JSON stdout parses" "$OUT/preflight.json"

# ---------------------------------------------------------------------------------------------------------------
echo "* providers"
t "provider models --provider baseten --region northeurope" 0 bash "$UMBRA" provider models --provider baseten --region northeurope
has "region N/A" "northeurope: N/A (not exposed by provider)"
has "Model APIs listed" "deepseek-ai/DeepSeek-V3-0324"
has "dedicated listed" "my-qwen-dedicated"
t "provider models --provider fireworks" 0 env FIREWORKS_API_KEY=fw-env-key-0001 bash "$UMBRA" provider models --provider fireworks --region swedencentral
has "fireworks serverless" "accounts/fireworks/models/deepseek-v3"
has "fireworks on foundry" "FW-DeepSeek-V3"
t "provider register --provider fireworks" 0 env FIREWORKS_API_KEY=fw-secret-value-0001 bash "$UMBRA" provider register --provider fireworks
hasre "feature requested" "feature Fireworks.EnableDeploy +registration requested"
hasre "secret stored" "^PASS +provider +secret fireworks-api-key +stored in kv-umbra-test"
hasnot "key not printed" "fw-secret-value-0001"
if grep -q -- "fw-secret-value-0001" "$AZ_STUB_LOG"; then bad "key never on the az command line"; else ok "key never on the az command line"; fi
if grep -q -- "keyvault secret set .*--file" "$AZ_STUB_LOG"; then ok "secret set uses --file"; else bad "secret set uses --file"; fi
t "unsupported provider -> exit 2" 2 bash "$UMBRA" provider models --provider nope

# ---------------------------------------------------------------------------------------------------------------
echo "* candidates"
cp "$ROOT/config/umbra.config.example.yaml" "$OUT/cand.yaml"
t "candidates list" 0 bash "$UMBRA" candidates list --config "$OUT/cand.yaml"
has "list shows fw-llama" "fw-llama"
has "list shows per-hour pricing" "3.20 USD/hour"
t "candidates add" 0 bash "$UMBRA" candidates add --config "$OUT/cand.yaml" --id fw-qwen --type external \
  --model accounts/fireworks/models/qwen3-235b-a22b --base-url https://api.fireworks.ai/inference/v1 --input-price 0.22 --output-price 0.88
has "next step uses the provider family" "provider register --provider fireworks"
t "candidates add duplicate -> exit 1" 1 bash "$UMBRA" candidates add --config "$OUT/cand.yaml" --id fw-qwen --type external --model x --base-url https://x/v1
t "candidates add legacy type -> exit 2" 2 bash "$UMBRA" candidates add --config "$OUT/cand.yaml" --id old --type fireworks --model x
t "candidates add --no-create on external -> exit 2" 2 bash "$UMBRA" candidates add --config "$OUT/cand.yaml" --id x2 --type external --model x --base-url https://x/v1 --no-create
t "candidates add baseten-foundry" 0 bash "$UMBRA" candidates add --config "$OUT/cand.yaml" --id bt-new --type baseten-foundry \
  --deployment bt-new --model-name B10-GLM-5.3 --account-rg rg-ai-new --account my-foundry-new --project p-new --no-create
t "config valid after Foundry add" 0 bash "$UMBRA" config validate --config "$OUT/cand.yaml"
if grep -q "    create: false" "$OUT/cand.yaml" && grep -q "    project_name: p-new" "$OUT/cand.yaml"; then ok "--no-create / --project written"; else bad "--no-create / --project written"; fi
t "candidates remove Foundry add" 0 bash "$UMBRA" candidates remove --config "$OUT/cand.yaml" --id bt-new
t "candidates list after add" 0 bash "$UMBRA" candidates list --config "$OUT/cand.yaml"
has "new candidate listed" "accounts/fireworks/models/qwen3-235b-a22b"
t "config still valid after add" 0 bash "$UMBRA" config validate --config "$OUT/cand.yaml"
t "candidates remove" 0 bash "$UMBRA" candidates remove --config "$OUT/cand.yaml" --id fw-qwen
if diff -q "$ROOT/config/umbra.config.example.yaml" "$OUT/cand.yaml" >/dev/null; then ok "add + remove round-trip is byte-identical (comments kept)"; else bad "add + remove round-trip" "$(diff "$ROOT/config/umbra.config.example.yaml" "$OUT/cand.yaml" | head -5)"; fi
t "remove middle candidate with comments" 0 bash "$UMBRA" candidates remove --config "$OUT/cand.yaml" --id fw-llama
if grep -q "External OpenAI-compatible endpoints. Key in Key Vault" "$OUT/cand.yaml"; then bad "attached comments removed"; else ok "attached comments removed"; fi
if grep -q "# Baseten Model APIs" "$OUT/cand.yaml"; then ok "neighbour comments kept"; else bad "neighbour comments kept"; fi
t "config valid after remove" 0 bash "$UMBRA" config validate --config "$OUT/cand.yaml"
t "remove unknown -> exit 1" 1 bash "$UMBRA" candidates remove --config "$OUT/cand.yaml" --id ghost
t "candidates test foundry" 0 bash "$UMBRA" candidates test --id foundry-mini
hasre "test PASS" "^PASS +candidates +test foundry-mini +HTTP 200"
has "tokens and cost" "12 prompt + 14 completion tokens, cost 0.000027 USD"
has "answer excerpt" 'Hello! I am ready to help with "UMBRA" tests.'
t "candidates test external (auth map)" 0 bash "$UMBRA" candidates test --id vllm-onprem --prompt "Say hi"
has "fixed cost" "fixed 3.20 USD/hour"
t "candidates test without key -> exit 1" 1 bash "$UMBRA" candidates test --id fw-llama

# ---------------------------------------------------------------------------------------------------------------
echo "* policy render"
t "policy render (eventhub)" 0 bash "$UMBRA" policy render --out "$OUT/pol-eh"
t "policy render (apim-fanout)" 0 bash "$UMBRA" policy render --mode apim-fanout --out "$OUT/pol-fan"
for f in "$OUT"/pol-eh/*.xml "$OUT"/pol-fan/*.xml; do
  if grep -qE '__(CANDIDATE_CALLS|AUTH_CHOOSE|PRODUCTION_BACKEND_ID|CANDIDATE_ID|PROVIDER_TYPE|MODEL|TIMEOUT|CANDIDATES_PATH|OVERRIDES_B64|MIN_MAX_TOKENS)__' "$f"; then bad "no placeholder left in ${f#"$OUT"/}"; else ok "no placeholder left in ${f#"$OUT"/}"; fi
done
LOG="$OUT/pol-fan/fragment-umbra-shadow-capture.xml"
o=$(grep -c '<send-one-way-request' "$LOG"); c=$(grep -c '</send-one-way-request>' "$LOG")
if [[ "$o" == 4 && "$c" == 4 ]]; then ok "one send-one-way-request per enabled candidate (4)"; else bad "send-one-way-request count" "open $o close $c"; fi
has "fragment root" "<fragment>"
has "candidate id rendered" "<value>fw-llama</value>"
LOG="$OUT/pol-fan/umbra-candidates-api-policy.xml"
has "auth choose rendered" '== "vllm-onprem")'
has "managed identity for foundry" '<authentication-managed-identity resource="https://cognitiveservices.azure.com" />'
for tag in policies inbound backend outbound on-error choose when; do
  o=$(grep -o "<$tag[ >]" "$LOG" | wc -l); c=$(grep -o "</$tag>" "$LOG" | wc -l)
  if [[ "$o" == "$c" ]]; then ok "balanced <$tag> ($o)"; else bad "balanced <$tag>" "open $o close $c"; fi
done
LOG="$OUT/pol-eh/umbra-api-policy.xml"
has "production backend id" 'backend-id="umbra-production"'

# ---------------------------------------------------------------------------------------------------------------
echo "* env / evaluate / demo / deploy"
t "env from outputs" 0 bash "$UMBRA" env --outputs "$FIX/tf-outputs.json"
hasnot "apim key masked" "apim-test-key-0123456789"
LOG="$OUT/state/env"; has "env file gateway" "export UMBRA_GATEWAY_URL='https://apim-contoso.azure-api.net'"
has "env file key" "export UMBRA_APIM_KEY='apim-test-key-0123456789'"
has "endpoint from umbra_api_base_url" "export UMBRA_ENDPOINT='https://apim-contoso.azure-api.net/umbra/openai'"
has "api path from umbra_api_path" "export UMBRA_API_PATH='umbra/openai'"
has "event hub namespace" "export UMBRA_EVENTHUB_NAMESPACE='evhns-umbra-dev'"
has "results container" "export UMBRA_RESULTS_CONTAINER='captures'"
has "scoreboard account" "export UMBRA_SCOREBOARD_ACCOUNT='stumbraweb01'"
has "apim subscription umbra-clients" "export UMBRA_APIM_SUBSCRIPTION='umbra-clients'"
if grep -q "service/apim-contoso/subscriptions/umbra-clients/listSecrets" "$AZ_STUB_LOG"; then ok "listSecrets on umbra-clients"; else bad "listSecrets on umbra-clients"; fi
LOG="$OUT/state/env.ps1"; has "env.ps1 gateway" "\$env:UMBRA_GATEWAY_URL = 'https://apim-contoso.azure-api.net'"
t "evaluate --dry-run" 0 bash "$UMBRA" evaluate --dry-run --run-id r1 --publish
has "download-batch planned" "az storage blob download-batch --auth-mode login --account-name stumbradev01"
has "evaluator planned" "-m umbra_evaluator run --config"
has "publish to the scoreboard account" "--account-name stumbraweb01 --container-name '\$web'"
t "evaluate --input missing -> exit 2" 2 bash "$UMBRA" evaluate --input "$OUT/none.jsonl" --lang python
t "clean traces --dry-run" 0 bash "$UMBRA" clean traces --dry-run --local
has "blob list planned" "az storage blob list --auth-mode login --account-name stumbradev01 --container-name captures --prefix captures/"
has "delete-batch planned" "az storage blob delete-batch --auth-mode login --account-name stumbradev01 --source captures --pattern 'captures/*'"
if grep -q "storage blob delete-batch" "$AZ_STUB_LOG"; then bad "clean traces --dry-run calls nothing"; else ok "clean traces --dry-run calls nothing"; fi
t "clean traces without --yes off a terminal -> exit 1" 1 bash -c 'bash "$1" clean traces < /dev/null' _ "$UMBRA"
hasre "not confirmed" "^FAIL +clean +confirm +not running in a terminal"
if grep -q "storage blob delete-batch" "$AZ_STUB_LOG"; then bad "nothing deleted without --yes"; else ok "nothing deleted without --yes"; fi
mkdir -p "$OUT/state/captures/old" && printf '{}\n' > "$OUT/state/captures/old/captures.jsonl"
t "clean traces --yes --local" 0 bash "$UMBRA" clean traces --yes --local
hasre "capture blobs deleted" "^PASS +clean +delete +3 capture blob\(s\) deleted from stumbradev01/captures/captures/\*"
hasre "local captures removed" "^PASS +clean +local captures +removed [0-9]+ file\(s\)"
if [[ -d "$OUT/state/captures" ]]; then bad "local captures directory removed"; else ok "local captures directory removed"; fi
if grep -q "storage blob delete-batch .*--pattern captures/\*" "$AZ_STUB_LOG"; then ok "delete-batch called with the prefix pattern"; else bad "delete-batch called with the prefix pattern"; fi
t "clean traces, nothing under the prefix" 0 bash "$UMBRA" clean traces --yes --prefix captures/empty/
has "nothing to delete" "nothing to delete"
hasnot "no delete when empty" "deleted from"
t "clean traces --prefix with a glob -> exit 2" 2 bash "$UMBRA" clean traces --prefix 'captures/*'
python3() {
  local out="" prev="" a
  for a in "$@"; do [[ "$prev" == "--out" ]] && out=$a; prev=$a; done
  if [[ "$*" == *"umbra_emulator dry-run"* ]]; then mkdir -p "$(dirname "$out")"; printf '{"schema":"umbra-capture/v1"}\n' > "$out"; fi
  if [[ "$*" == *"umbra_evaluator run"* ]]; then mkdir -p "$out"; echo '<html></html>' > "$out/scoreboard.html"; fi
  return 0
}
export -f python3
sed "s|output_dir: results|output_dir: $OUT/results|" "$ROOT/config/umbra.config.yaml" > "$OUT/demo.yaml"
t "demo --dry-run (fake runtime)" 0 bash "$UMBRA" demo --dry-run --run-id demo1 --config "$OUT/demo.yaml"
has "demo scoreboard" "$OUT/results/demo1/scoreboard.html"
unset -f python3
if command -v python3 >/dev/null 2>&1 && [[ -d "$ROOT/emulator/python/src/umbra_emulator" && -d "$ROOT/evaluator/python/src/umbra_evaluator" ]]; then
  sed -e "s|output_dir: results|output_dir: $OUT/results-real|" -e "s|monthly_requests: auto|monthly_requests: 1500000|" "$ROOT/config/umbra.config.yaml" > "$OUT/demo-real.yaml"
  t "demo --dry-run (real Python emulator + evaluator, no Azure)" 0 bash "$UMBRA" demo --dry-run --run-id real1 --lang python --config "$OUT/demo-real.yaml"
  has "monthly requests forwarded" "--monthly-requests 1500000"
  has "dataset forwarded" "--dataset $ROOT/datasets/contoso-customer-support/cases.jsonl"
  hasre "real scoreboard" "^PASS +demo +scoreboard"
  for f in scoreboard.html results.json; do
    if [[ -s "$OUT/results-real/real1/$f" ]]; then ok "real demo wrote $f"; else bad "real demo wrote $f"; fi
  done
  json_ok "real results.json parses" "$OUT/results-real/real1/results.json"
  if [[ -s "$OUT/state/captures/real1/captures.jsonl" ]]; then ok "real captures written"; else bad "real captures written"; fi
else
  echo "  skip real demo: python3 or the emulator / evaluator packages are missing"
fi
t "smoke without .umbra/env -> exit 2" 2 env UMBRA_STATE_DIR="$OUT/empty-state" bash "$UMBRA" smoke
if env PATH="$ORIG_PATH" bash -c 'command -v terraform' >/dev/null 2>&1; then
  echo "  skip terraform-missing test: a real terraform is installed on this machine"
else
  t "deploy without terraform -> exit 2" 2 bash "$UMBRA" deploy --plan-only
fi

# ---------------------------------------------------------------------------------------------------------------
echo "* foundry provisioning (deploy with the terraform stub)"
eval "terraform() { bash '$FIX/terraform/terraform' \"\$@\"; }"
export -f terraform
export TF_STUB_LOG="$OUT/tf-calls.log"
PROV="$OUT/state/foundry-provision.tfvars.json"
t "deploy --plan-only, everything exists" 0 bash "$UMBRA" deploy --skip-preflight --plan-only
hasre "rg reused" "^PASS +provision +resource group rg-ai-prod +exists - reused"
hasre "account reused" "^PASS +provision +account my-foundry +exists in rg-ai-prod"
hasre "project reused" "^PASS +provision +project my-foundry/my-project +exists - reused"
hasre "production reused" "^PASS +provision +deployment my-foundry/gpt-4o-prod +production: exists - reused unchanged"
LOG=$PROV; has "nothing to create" '"deployments": [],'
if grep -q -- "-var-file=$PROV" "$TF_STUB_LOG" && ! grep -q " apply " "$TF_STUB_LOG"; then ok "plan uses the var-file, no apply"; else bad "plan uses the var-file, no apply" "$(cat "$TF_STUB_LOG")"; fi

cp "$ROOT/config/umbra.config.yaml" "$OUT/prov.yaml"
sed -i.bak -e 's/deployment_name: gpt-4o-prod/deployment_name: missing-prod/' \
  -e 's/^  deployment_name: gpt-4.1$/  deployment_name: missing-judge\n  model_name: gpt-4.1/' "$OUT/prov.yaml"
bash "$UMBRA" candidates add --config "$OUT/prov.yaml" --id fw-ds --type fireworks-foundry --deployment fw-ds \
  --model-name FW-DeepSeek-V3 --account-rg rg-new --account new-acct --project p1 --capacity 20 >/dev/null 2>&1
: > "$TF_STUB_LOG"
t "Fireworks.EnableDeploy not registered -> exit 1" 1 bash "$UMBRA" deploy --config "$OUT/prov.yaml" --skip-preflight --plan-only
hasre "feature FAIL" "^FAIL +provision +feature Fireworks.EnableDeploy +NotRegistered - needed by candidate fw-ds \(new-acct/fw-ds\)"
if grep -q " plan " "$TF_STUB_LOG"; then bad "no terraform plan without the feature"; else ok "no terraform plan without the feature"; fi
export AZ_STUB_SCENARIO=registered
t "deploy --plan-only, missing production + judge deployments + new candidate account" 0 bash "$UMBRA" deploy --config "$OUT/prov.yaml" --skip-preflight --plan-only
hasre "feature PASS" "^PASS +provision +feature Fireworks.EnableDeploy +Registered"
hasre "production deployment created" "^INFO +provision +deployment my-foundry/missing-prod +production: missing - Terraform will create gpt-4o 2024-11-20"
hasre "judge deployment created" "^INFO +provision +deployment my-foundry/missing-judge +judge: missing - Terraform will create gpt-4.1 2025-04-14"
hasre "missing rg created" "^INFO +provision +resource group rg-new +missing - Terraform will create it"
hasre "missing account created" "^INFO +provision +account new-acct +missing - Terraform will create it in rg-new"
hasre "missing project created" "^INFO +provision +project new-acct/p1 +missing - Terraform will create it"
hasre "candidate deployment created" "^INFO +provision +deployment new-acct/fw-ds +candidate fw-ds: missing - Terraform will create FW-DeepSeek-V3 1 \(Fireworks\)"
LOG=$PROV
has "rg listed" '"resource_groups": ["rg-new"]'
has "account listed" '"accounts": ["new-acct"]'
has "project listed" '"projects": ["new-acct/p1"]'
has "deployments listed" '"deployments": ["my-foundry/missing-prod", "new-acct/fw-ds", "my-foundry/missing-judge"]'
has "versions resolved" '"model_versions": {"my-foundry/missing-prod": "2024-11-20", "new-acct/fw-ds": "1", "my-foundry/missing-judge": "2025-04-14"}'
json_ok "provision file is JSON" "$PROV"
if grep -q "deployment create" "$AZ_STUB_LOG"; then bad "never created with az"; else ok "never created with az"; fi
t "quota for the deployments being created" 0 bash "$UMBRA" check quota --config "$OUT/prov.yaml" --region swedencentral --brief
hasre "production quota" "^PASS +quota +pool OpenAI.GlobalStandard.gpt-4o +requested 1 <= free 300 .* for production"
hasre "judge quota" "^PASS +quota +pool OpenAI.GlobalStandard.gpt-4.1 +requested 50 <= free 400 .* for judge"
hasre "existing candidate not counted" "^INFO +quota +foundry-mini +deployment gpt-4.1-mini already exists"
t "quota for a candidate account being created" 0 bash "$UMBRA" check quota --config "$OUT/prov.yaml" --region spaincentral --brief
hasre "candidate quota" "^PASS +quota +pool Fireworks.GlobalStandard.FW-DeepSeek-V3 +requested 20 <= free 100 .* for fw-ds"

sed -i.bak 's/    project_name: p1/    project_name: p1\n    create: false/' "$OUT/prov.yaml"
: > "$TF_STUB_LOG"
t "create: false on a missing account -> exit 1" 1 bash "$UMBRA" deploy --config "$OUT/prov.yaml" --skip-preflight --plan-only
hasre "create false FAIL" "^FAIL +provision +account new-acct +not found in rg-new and create: false"
if grep -q " plan " "$TF_STUB_LOG"; then bad "no terraform plan after a FAIL"; else ok "no terraform plan after a FAIL"; fi
t "check foundry: missing account, create false -> exit 1" 1 bash "$UMBRA" check foundry --config "$OUT/prov.yaml" --name new-acct --rg rg-new
sed -i.bak '/^    create: false$/d' "$OUT/prov.yaml"
t "check foundry: missing account deploy will create" 0 bash "$UMBRA" check foundry --config "$OUT/prov.yaml" --name new-acct --rg rg-new
hasre "account will be created" "^INFO +foundry +exists +new-acct not found in rg-new - ./umbra.sh deploy will create it"
hasre "catalog checked" "^PASS +foundry +fw-ds catalog"
t "check foundry: feature not registered -> exit 1" 1 env AZ_STUB_SCENARIO=none bash "$UMBRA" check foundry --config "$OUT/prov.yaml" --name new-acct --rg rg-new
hasre "check foundry feature FAIL" "^FAIL +foundry +feature Fireworks.EnableDeploy"
t "check provider: fireworks-foundry needs the feature" 1 env AZ_STUB_SCENARIO=none bash "$UMBRA" check provider --config "$OUT/prov.yaml" --provider fireworks
hasre "check provider feature FAIL" "^FAIL +provider +feature Fireworks.EnableDeploy +NotRegistered - required for Fireworks models on Foundry"
unset AZ_STUB_SCENARIO

printf '%s\n' 'azurerm_cognitive_deployment.production[0]' 'module.core.azurerm_resource_group.this[0]' > "$OUT/tf-state.txt"
t "deployment owned by the state stays managed" 0 env TF_STUB_STATE="$OUT/tf-state.txt" bash "$UMBRA" deploy --skip-preflight --plan-only
hasre "kept" "^INFO +provision +deployment my-foundry/gpt-4o-prod +production: created by UMBRA \(Terraform state\) - kept"
LOG=$PROV; has "owned deployment listed" '"deployments": ["my-foundry/gpt-4o-prod"]'
t "terraform state list error -> exit 1" 1 env TF_STUB_STATE="$OUT/no-such-state.txt" bash "$UMBRA" deploy --skip-preflight --plan-only
hasre "state error FAIL" "^FAIL +deploy +terraform state"
unset -f terraform; unset TF_STUB_LOG

# ---------------------------------------------------------------------------------------------------------------
echo "* pricing update (Azure Retail Prices API stub)"
cp "$ROOT/config/umbra.config.yaml" "$OUT/price.yaml"
t "pricing update --dry-run" 0 bash "$UMBRA" pricing update --config "$OUT/price.yaml" --dry-run
hasre "production already official" "^PASS +pricing +production +gpt-4o 2024-11-20 \(swedencentral, global\): already the official price"
hasre "candidate would change" "^INFO +pricing +candidate foundry-mini +gpt-4.1-mini 2025-04-14 .*cached unset -> 0.10 \(dry run\)"
hasre "external skipped" "^INFO +pricing +candidate fw-llama +type external"
if cmp -s "$ROOT/config/umbra.config.yaml" "$OUT/price.yaml"; then ok "dry run leaves the file unchanged"; else bad "dry run leaves the file unchanged"; fi
t "pricing update" 0 bash "$UMBRA" pricing update --config "$OUT/price.yaml"
hasre "config updated" "^PASS +pricing +config +2 pricing block\(s\) updated"
LOG="$OUT/price.yaml"
has "cached price added (flow map)" "    pricing: { input_per_1m: 0.40, output_per_1m: 1.60, cached_input_per_1m: 0.10 }"
has "judge pricing added" "  pricing: { input_per_1m: 2.00, output_per_1m: 8.00, cached_input_per_1m: 0.50 }"
has "comments kept" "# illustrative — replace with your contracted price"
t "config valid after pricing update" 0 bash "$UMBRA" config validate --config "$OUT/price.yaml"
t "pricing update is idempotent" 0 bash "$UMBRA" pricing update --config "$OUT/price.yaml"
hasre "nothing to update" "^INFO +pricing +config +nothing to update"
cp "$ROOT/config/umbra.config.example.yaml" "$OUT/price-ex.yaml"
sed -i.bak -e 's/^    input_per_1m: 2.50 /    input_per_1m: 9.99 /' -e 's/model_name: gpt-4.1-mini$/model_name: gpt-4.1-nano/' "$OUT/price-ex.yaml"
t "pricing update (block pricing, Fireworks / Baseten on Foundry)" 0 bash "$UMBRA" pricing update --config "$OUT/price-ex.yaml"
hasre "not found -> WARN" "^WARN +pricing +candidate foundry-mini +no official global price for gpt-4.1-nano"
hasre "fireworks-foundry priced" "^PASS +pricing +candidate fw-deepseek +FW-DeepSeek-V3 1 \(swedencentral, global\): in 0.90 -> 1.14, out 0.90 -> 4.56, no cached-input price published"
hasre "baseten-foundry priced (B10- prefix)" "^PASS +pricing +candidate bt-glm +B10-GLM-5.3 1 .*in 0.60 -> 1.40, out 2.20 -> 4.40, cached unset -> 0.14"
hasre "custom-foundry skipped" "^INFO +pricing +candidate ft-mini +type custom-foundry"
LOG="$OUT/price-ex.yaml"
has "block value replaced, comment kept" "    input_per_1m: 2.50                # price per 1M input tokens"
has "block cached kept" "    cached_input_per_1m: 1.25         # optional"
t "config valid after block update" 0 bash "$UMBRA" config validate --config "$OUT/price-ex.yaml"

# ---------------------------------------------------------------------------------------------------------------
echo "* output hygiene"
t "no colour when not a TTY" 0 bash "$UMBRA" check apim
if grep -q $'\e\[' "$LOG"; then bad "no ANSI escapes"; else ok "no ANSI escapes"; fi
t "parity check" 0 bash "$TESTS_DIR/check-parity.sh"

PATH=$ORIG_PATH
echo
echo "Passed: $PASSED  Failed: $FAILED"
if (( FAILED > 0 )); then
  printf 'Failures:\n'; printf '  - %s\n' "${FAILURES[@]}"
  echo "Logs kept in $OUT"
  exit 1
fi
[[ -z "${KEEP_TEST_OUTPUT:-}" ]] && rm -rf "$OUT"
exit 0
