#!/usr/bin/env bash
# umbra candidates list|add|remove|test - manage candidates in the configuration file (text edits that keep
# every comment) and send a test chat completion to one candidate.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh candidates list   [--config <file>] [--output table|json]
       ./umbra.sh candidates add    --id <id> --type foundry|fireworks-foundry|baseten-foundry|custom-foundry|external [options]
       ./umbra.sh candidates remove --id <id>
       ./umbra.sh candidates test   --id <id> [--prompt "..."] [--max-tokens 64] [--vault <name>]

list     Table of candidates: id, type, model / deployment, enabled, pricing.
add      Appends a candidate block at the end of the candidates list (comments are preserved; fails when the
         id already exists). Options:
           --model <name>            Endpoint model id (external; custom-foundry with --base-url)
           --base-url <url>          OpenAI-compatible base URL (external; custom-foundry managed compute endpoint)
           --deployment <name>       Foundry deployment name (foundry / fireworks-foundry / baseten-foundry;
                                     custom-foundry existing deployment)
           --account <name>          Foundry account (default production.foundry_account_name)
           --account-rg <rg>         Foundry account resource group (default production.foundry_resource_group)
           --project <name>          Foundry project (default production.project_name)
           --location <region>       Region for resources deploy creates (default production.location / umbra.location)
           --api-key-secret <name>   Key Vault secret with the API key (external / custom-foundry endpoint;
                                     default <id>-api-key)
           --input-price <n>         Price per 1M input tokens
           --output-price <n>        Price per 1M output tokens
           --per-hour <n>            Fixed hosting cost per hour (instead of token prices)
           --no-create               create: false - account, project and deployment must already exist
           --model-name <name>       Catalog model name (Foundry types; default = --model, else the deployment)
           --model-version <v>       Catalog model version (used when deploy creates the deployment)
           --model-format <f>        Catalog model format (default OpenAI | Fireworks | Baseten per type)
           --sku <sku>               Deployment SKU (default GlobalStandard)
           --capacity <n>            Capacity in thousands of TPM or PTU (default 50)
           --disabled                Add the candidate with enabled: false
remove   Removes the candidate block (and the comment lines attached to it). The last candidate cannot be removed.
test     Sends one chat completion to the candidate and prints status, latency (ms), tokens, cost estimate and
         the first 200 characters of the answer. Foundry: az rest --resource https://cognitiveservices.azure.com
         to https://<account>.openai.azure.com/openai/v1/chat/completions (Entra ID). Others: az rest
         --skip-authorization-header with the key from Key Vault (or FIREWORKS_API_KEY / BASETEN_API_KEY /
         EXTERNAL_API_KEY by provider family), passed through a temporary 600 headers file.
           --prompt <text>           Prompt (default: "Reply with one short sentence: are you ready?")
           --max-tokens <n>          max_tokens (default 64)
           --vault <name>            Key Vault holding the API keys

Common flags: --config <file> (default config/umbra.config.yaml, env UMBRA_CONFIG), --output table|json,
              --no-color, --help
Exit codes: 0 OK, 1 failure (id exists / not found / test call failed), 2 invalid usage or prerequisites missing
EOF
}

yaml_scalar() {  # quote a value for YAML when needed
  local v=$1
  if [[ "$v" =~ ^[A-Za-z0-9_./@+-][A-Za-z0-9_./:@+-]*$ && ! "$v" =~ ^(true|false|null|yes|no|on|off|~)$ ]] && ! is_number "$v"; then
    printf '%s' "$v"
  else
    v=${v//\\/\\\\}; v=${v//\"/\\\"}
    printf '"%s"' "$v"
  fi
}

# locate the candidates block -> CS (key line), CE (end, exclusive), LC (last content line), IND (item indent)
locate_block() {
  local i n=${#L[@]}
  CS=-1; CE=$n; LC=-1; IND="  "
  for ((i = 0; i < n; i++)); do
    if [[ "${L[i]}" =~ ^candidates:[[:space:]]*(#.*)?$ ]]; then CS=$i; break; fi
    if [[ "${L[i]}" =~ ^candidates:[[:space:]]*[^[:space:]#] ]]; then
      fail candidates "config" "candidates is written as a flow collection - convert it to a block list (- id: ...) first"
      umbra_finish
    fi
  done
  (( CS < 0 )) && return 1
  for ((i = CS + 1; i < n; i++)); do
    if [[ "${L[i]}" =~ ^[^[:space:]#-] ]]; then CE=$i; break; fi
  done
  LC=$CS
  for ((i = CE - 1; i > CS; i--)); do
    if [[ -n "${L[i]//[[:space:]]/}" && "${L[i]}" =~ ^[[:space:]-] ]]; then LC=$i; break; fi
  done
  for ((i = CS + 1; i < CE; i++)); do
    if [[ "${L[i]}" =~ ^([[:space:]]*)-[[:space:]] ]]; then IND=${BASH_REMATCH[1]}; break; fi
  done
  return 0
}

write_config() {  # write L to the config file atomically
  local tmp="$UMBRA_CONFIG_PATH.umbra-edit.$$"
  printf '%s\n' "${L[@]}" > "$tmp" && mv "$tmp" "$UMBRA_CONFIG_PATH"
}

cmd_list() {
  cfg_load
  local n i id type model en
  n=$(cand_count)
  add_table "Candidates ($UMBRA_CONFIG_PATH)" "ID" "Type" "Model / deployment" "Enabled" "Pricing"
  for ((i = 0; i < n; i++)); do
    id=$(cand_get "$i" id); type=$(cand_get "$i" type)
    model=$(cand_model "$i")
    en=$(cfg_bool "candidates.$i.enabled" true)
    add_row "$id" "$type" "$model" "$en" "$(pricing_label "candidates.$i")"
  done
  info candidates "list" "$n candidate(s); production: $(cfg_get production.deployment_name) ($(pricing_label production))"
  umbra_finish
}

cmd_add() {
  [[ -z "$A_ID" ]] && die_usage "--id is required"
  [[ -z "$A_TYPE" ]] && die_usage "--type is required"
  in_list "$A_TYPE" "${CANDIDATE_TYPES[@]}" || die_usage "--type must be one of: ${CANDIDATE_TYPES[*]}"
  [[ "$A_ID" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die_usage "--id must be 1-40 lowercase letters, digits or '-'"
  local v
  for v in "$A_IN" "$A_OUT" "$A_PH" "$A_CAP"; do [[ -z "$v" ]] || is_number "$v" || die_usage "prices and capacity must be numbers (got '$v')"; done
  # mode: provisioned (Foundry deployment deploy may create) | deployment (existing custom-foundry) | endpoint
  local mode=endpoint
  if in_list "$A_TYPE" "${FOUNDRY_PROVISIONED_TYPES[@]}"; then mode=provisioned
  elif [[ "$A_TYPE" == "custom-foundry" && -z "$A_URL" ]]; then mode=deployment; fi
  case "$mode" in
    provisioned|deployment) [[ -z "$A_DEP" ]] && die_usage "--deployment is required for $A_TYPE candidates${A_URL:+ (or --base-url + --model for custom-foundry)}" ;;
    endpoint)
      [[ -z "$A_MODEL" ]] && die_usage "--model is required for $A_TYPE candidates with --base-url"
      [[ -z "$A_URL" ]] && die_usage "--base-url is required for $A_TYPE candidates"
      [[ "$A_URL" =~ ^https?:// ]] || die_usage "--base-url must start with http:// or https://" ;;
  esac
  if [[ "$mode" != "provisioned" ]]; then
    [[ -n "$A_NOCREATE$A_PROJECT$A_LOCATION$A_MVERSION$A_MFORMAT$A_SKU$A_CAP" ]] &&
      die_usage "--no-create, --project, --location, --model-version/format, --sku and --capacity only apply to foundry / fireworks-foundry / baseten-foundry"
  fi
  [[ "$mode" == "endpoint" && -n "$A_ACCOUNT$A_RG" ]] && die_usage "--account / --account-rg do not apply to $A_TYPE candidates with --base-url"

  cfg_load
  if cand_index "$A_ID" >/dev/null; then
    fail candidates "add" "candidate '$A_ID' already exists in $UMBRA_CONFIG_PATH"
    umbra_finish
  fi
  mapfile -t L < "$UMBRA_CONFIG_PATH"
  L=("${L[@]%$'\r'}")
  if ! locate_block; then
    L+=("" "candidates:")
    locate_block
  fi
  local k="$IND  "
  local -a B=()
  B+=("${IND}- id: $A_ID")
  B+=("${k}type: $A_TYPE")
  [[ -n "$A_DISABLED" ]] && B+=("${k}enabled: false")
  if [[ "$mode" != "endpoint" ]]; then
    [[ -n "$A_RG" ]] && B+=("${k}foundry_resource_group: $(yaml_scalar "$A_RG")")
    [[ -n "$A_ACCOUNT" ]] && B+=("${k}foundry_account_name: $(yaml_scalar "$A_ACCOUNT")")
    [[ -n "$A_PROJECT" ]] && B+=("${k}project_name: $(yaml_scalar "$A_PROJECT")")
    [[ -n "$A_LOCATION" ]] && B+=("${k}location: $(yaml_scalar "$A_LOCATION")")
    B+=("${k}deployment_name: $(yaml_scalar "$A_DEP")")
    if [[ "$mode" == "provisioned" ]]; then
      B+=("${k}model_name: $(yaml_scalar "${A_MNAME:-${A_MODEL:-$A_DEP}}")")
      [[ -n "$A_NOCREATE" ]] && B+=("${k}create: false")
      [[ -n "$A_MFORMAT" ]] && B+=("${k}model_format: $(yaml_scalar "$A_MFORMAT")")
      [[ -n "$A_MVERSION" ]] && B+=("${k}model_version: \"$A_MVERSION\"")
      [[ -n "$A_SKU" ]] && B+=("${k}sku: $A_SKU")
      [[ -n "$A_CAP" ]] && B+=("${k}capacity: $A_CAP")
    else
      [[ -n "$A_MNAME" ]] && B+=("${k}model_name: $(yaml_scalar "$A_MNAME")")
    fi
  else
    B+=("${k}model: $(yaml_scalar "$A_MODEL")")
    B+=("${k}base_url: $(yaml_scalar "$A_URL")")
    [[ -n "$A_SECRET" ]] && B+=("${k}api_key_secret: $(yaml_scalar "$A_SECRET")")
  fi
  if [[ -n "$A_PH" ]]; then
    B+=("${k}pricing: { per_hour: $A_PH }")
  else
    B+=("${k}pricing: { input_per_1m: ${A_IN:-0}, output_per_1m: ${A_OUT:-0} }")
  fi
  local -a OUT=("${L[@]:0:LC+1}")
  [[ -n "${L[LC]//[[:space:]]/}" && $LC -ne $CS ]] && OUT+=("")
  OUT+=("${B[@]}")
  OUT+=("${L[@]:LC+1}")
  L=("${OUT[@]}")
  write_config
  if yaml_load "$UMBRA_CONFIG_PATH" && cand_index "$A_ID" >/dev/null; then
    pass candidates "add" "candidate '$A_ID' ($A_TYPE) added to $UMBRA_CONFIG_PATH"
  else
    fail candidates "add" "the file was written but '$A_ID' could not be read back - check $UMBRA_CONFIG_PATH"
  fi
  if [[ -z "$A_PH" && -z "$A_IN" && -z "$A_OUT" ]]; then
    warn candidates "pricing" "no price given - '$A_ID' is reported as unpriced (use --input-price/--output-price or --per-hour)"
  fi
  if [[ "$mode" == "endpoint" ]]; then
    local fam
    fam=$(cand_provider "$(cand_index "$A_ID")")
    [[ "$fam" == "foundry" ]] && fam=external
    info candidates "next steps" "./umbra.sh provider register --provider $fam ; ./umbra.sh candidates test --id $A_ID ; ./umbra.sh deploy"
  else
    info candidates "next steps" "./umbra.sh check foundry ; ./umbra.sh candidates test --id $A_ID ; ./umbra.sh deploy"
  fi
  umbra_finish
}

cmd_remove() {
  [[ -z "$A_ID" ]] && die_usage "--id is required"
  cfg_load
  if ! cand_index "$A_ID" >/dev/null; then
    fail candidates "remove" "candidate '$A_ID' not found in $UMBRA_CONFIG_PATH"
    umbra_finish
  fi
  if (( $(cand_count) <= 1 )); then
    fail candidates "remove" "cannot remove the last candidate - at least one is required"
    umbra_finish
  fi
  mapfile -t L < "$UMBRA_CONFIG_PATH"
  L=("${L[@]%$'\r'}")
  locate_block
  local -a starts=()
  local i j s e found=-1 il=${#IND}
  local re='^[[:space:]]*(-[[:space:]]+)?id:[[:space:]]*["'"'"']?([a-z0-9-]+)["'"'"']?[[:space:]]*(#.*)?$'
  for ((i = CS + 1; i <= LC; i++)); do
    [[ "${L[i]}" =~ ^${IND}-[[:space:]] ]] && starts+=("$i")
  done
  for ((j = 0; j < ${#starts[@]}; j++)); do
    s=${starts[j]}
    if (( j + 1 < ${#starts[@]} )); then e=${starts[j+1]}; else e=$((LC + 1)); fi
    for ((i = s; i < e; i++)); do
      if [[ "${L[i]}" =~ $re && "${BASH_REMATCH[2]}" == "$A_ID" ]]; then
        found=$j; break 2
      fi
    done
  done
  if (( found < 0 )); then
    fail candidates "remove" "could not locate the block of '$A_ID' (unusual layout) - edit $UMBRA_CONFIG_PATH by hand"
    umbra_finish
  fi
  _indent_of() { local x=${1%%[![:space:]]*}; echo "${#x}"; }
  _is_blank() { [[ -z "${1//[[:space:]]/}" ]]; }
  _is_comment() { [[ "$1" =~ ^[[:space:]]*# ]]; }
  while (( e - 1 > s )) && { _is_blank "${L[e-1]}" || { _is_comment "${L[e-1]}" && (( $(_indent_of "${L[e-1]}") <= il )); }; }; do ((e--)); done
  while (( s - 1 > CS )) && _is_comment "${L[s-1]}" && (( $(_indent_of "${L[s-1]}") <= il )) && [[ "${L[s-1]}" =~ ^[[:space:]] ]]; do ((s--)); done
  local -a OUT=("${L[@]:0:s}" "${L[@]:e}")
  if (( s > 0 && s < ${#OUT[@]} )) && _is_blank "${OUT[s-1]}" && _is_blank "${OUT[s]}"; then
    OUT=("${OUT[@]:0:s}" "${OUT[@]:s+1}")
  fi
  L=("${OUT[@]}")
  write_config
  if yaml_load "$UMBRA_CONFIG_PATH" && ! cand_index "$A_ID" >/dev/null; then
    pass candidates "remove" "candidate '$A_ID' removed from $UMBRA_CONFIG_PATH ($(cand_count) left)"
  else
    fail candidates "remove" "'$A_ID' is still present or the file no longer parses - check $UMBRA_CONFIG_PATH"
  fi
  umbra_finish
}

cmd_test() {
  [[ -z "$A_ID" ]] && die_usage "--id is required"
  [[ "$A_MAXTOK" =~ ^[0-9]+$ ]] || die_usage "--max-tokens must be an integer"
  cfg_load
  local i
  if ! i=$(cand_index "$A_ID"); then
    fail candidates "test" "candidate '$A_ID' not found in $UMBRA_CONFIG_PATH"
    umbra_finish
  fi
  section "Test call to $A_ID"
  require_az
  local type model url body rc t0 t1 ms
  type=$(cand_get "$i" type)
  model=$(cand_model "$i")
  if cand_is_foundry "$i"; then
    [[ -z "$model" ]] && model=$(cand_get "$i" deployment_name)
  else
    model=$(cand_get "$i" model)
  fi
  body="{\"model\": $(json_str "$model"), \"messages\": [{\"role\": \"user\", \"content\": $(json_str "$A_PROMPT")}], \"max_tokens\": $A_MAXTOK}"
  umbra_tmp_file body
  local bf=$UMBRA_TMP
  printf '%s' "$body" > "$bf"
  if cand_is_foundry "$i"; then
    url="https://$(cand_account "$i").openai.azure.com/openai/v1/chat/completions"
    t0=$(now_ms)
    az_run rest --method post --resource https://cognitiveservices.azure.com --url "$url" --body "@$bf" --headers "Content-Type=application/json"
    rc=$?
    t1=$(now_ms)
  else
    local key="" secret header prefix envname authmode
    secret=$(cand_secret "$i"); header=$(cand_auth_header "$i"); prefix=$(cand_auth_prefix "$i")
    authmode=$(cand_get "$i" auth); [[ "$(cfg_kind "candidates.$i.auth")" == "map" ]] && authmode=""
    envname=$(provider_key_env "$(cand_provider "$i")")
    [[ -z "$envname" ]] && envname=EXTERNAL_API_KEY
    [[ "$authmode" == "none" ]] && header=none
    if [[ "${header,,}" != "none" ]]; then
      if [[ -n "${!envname:-}" ]]; then
        key=${!envname}
      elif [[ -n "$secret" ]] && vault_resolve "$A_VAULT" && kv_secret_get "$UMBRA_VAULT" "$secret" && ! is_placeholder_secret "$UMBRA_SECRET"; then
        key=$UMBRA_SECRET
      else
        fail candidates "test $A_ID" "no usable API key (Key Vault secret ${secret:-?} or \$$envname) - run: ./umbra.sh provider register --provider $(lower "${envname%%_*}")"
        rm -f "$bf"
        umbra_finish
      fi
    fi
    url="$(cand_get "$i" base_url)"
    url="${url%/}/chat/completions"
    t0=$(now_ms)
    rest_external post "$url" "$header" "$prefix$key" --body "@$bf"
    rc=$?
    t1=$(now_ms)
  fi
  rm -f "$bf"
  ms=$(( t1 - t0 ))
  add_table "Test call $A_ID" "Status" "Latency (ms)" "Prompt tokens" "Completion tokens" "Cost" "Answer (first 200 chars)"
  if (( rc != 0 )); then
    local st
    st=$(az_http_status)
    [[ "$st" == "0" ]] && st="error"
    add_row "$st" "$ms" "-" "-" "-" "$(az_err_summary)"
    fail candidates "test $A_ID" "HTTP $st after $ms ms calling $url: $(az_err_summary)"
    umbra_finish
  fi
  local content pt ct cost cur in out ph finish
  content=$(json_get "$AZ_OUT" choices.0.message.content)
  pt=$(json_get "$AZ_OUT" usage.prompt_tokens); ct=$(json_get "$AZ_OUT" usage.completion_tokens)
  finish=$(json_get "$AZ_OUT" choices.0.finish_reason)
  pt=${pt:-0}; ct=${ct:-0}
  cur=$(cfg_get "candidates.$i.pricing.currency" "$(cfg_get production.pricing.currency USD)")
  ph=$(cfg_get "candidates.$i.pricing.per_hour")
  if [[ -n "$ph" ]]; then
    cost="fixed $ph $cur/hour"
  else
    in=$(cfg_get "candidates.$i.pricing.input_per_1m" 0); out=$(cfg_get "candidates.$i.pricing.output_per_1m" 0)
    cost="$(awk -v a="$pt" -v b="$ct" -v x="$in" -v y="$out" 'BEGIN { printf "%.6f", (a * x + b * y) / 1000000 }') $cur"
  fi
  local short
  _sanitize "$content"; short=${_S:0:200}
  add_row "200" "$ms" "$pt" "$ct" "$cost" "$short"
  pass candidates "test $A_ID" "HTTP 200 in $ms ms, $pt prompt + $ct completion tokens, cost $cost, finish_reason ${finish:-n/a}"
  info candidates "answer" "$short"
  umbra_finish
}

main() {
  local action=""
  A_ID=""; A_TYPE=""; A_MODEL=""; A_URL=""; A_DEP=""; A_ACCOUNT=""; A_RG=""; A_SECRET=""; A_IN=""; A_OUT=""; A_PH=""
  A_NOCREATE=""; A_PROJECT=""; A_LOCATION=""; A_MNAME=""; A_MVERSION=""; A_MFORMAT=""; A_SKU=""; A_CAP=""; A_DISABLED=""
  A_PROMPT="Reply with one short sentence: are you ready?"; A_MAXTOK=64; A_VAULT=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      list|add|remove|test) [[ -z "$action" ]] || die_usage "only one action allowed"; action=$1; shift ;;
      --id) need_value "$@"; A_ID=$2; shift 2 ;;
      --type) need_value "$@"; A_TYPE=${2,,}; shift 2 ;;
      --model) need_value "$@"; A_MODEL=$2; shift 2 ;;
      --base-url) need_value "$@"; A_URL=$2; shift 2 ;;
      --deployment) need_value "$@"; A_DEP=$2; shift 2 ;;
      --account) need_value "$@"; A_ACCOUNT=$2; shift 2 ;;
      --account-rg) need_value "$@"; A_RG=$2; shift 2 ;;
      --api-key-secret) need_value "$@"; A_SECRET=$2; shift 2 ;;
      --input-price) need_value "$@"; A_IN=$2; shift 2 ;;
      --output-price) need_value "$@"; A_OUT=$2; shift 2 ;;
      --per-hour) need_value "$@"; A_PH=$2; shift 2 ;;
      --no-create) A_NOCREATE=1; shift ;;
      --project) need_value "$@"; A_PROJECT=$2; shift 2 ;;
      --location) need_value "$@"; A_LOCATION=$2; shift 2 ;;
      --model-name) need_value "$@"; A_MNAME=$2; shift 2 ;;
      --model-version) need_value "$@"; A_MVERSION=$2; shift 2 ;;
      --model-format) need_value "$@"; A_MFORMAT=$2; shift 2 ;;
      --sku) need_value "$@"; A_SKU=$2; shift 2 ;;
      --capacity) need_value "$@"; A_CAP=$2; shift 2 ;;
      --disabled) A_DISABLED=1; shift ;;
      --prompt) need_value "$@"; A_PROMPT=$2; shift 2 ;;
      --max-tokens) need_value "$@"; A_MAXTOK=$2; shift 2 ;;
      --vault) need_value "$@"; A_VAULT=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  [[ -z "$action" ]] && die_usage "an action is required: list | add | remove | test"
  umbra_setup "candidates $action"
  case "$action" in
    list) cmd_list ;;
    add) cmd_add ;;
    remove) cmd_remove ;;
    test) cmd_test ;;
  esac
}

main "$@"
