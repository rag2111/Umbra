#!/usr/bin/env bash
# umbra config validate - native structural validation of config/umbra.config.yaml against the rules of
# config/umbra.schema.json (required sections and keys, per-type candidate fields, enums, numeric ranges,
# patterns, unique candidate ids, unknown keys). No az needed.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh config validate [--config <file>] [--output table|json]

Validates the configuration file natively (no Python, no yq) against the rules of config/umbra.schema.json:
required sections and keys, candidate fields per type, enums, numeric ranges (e.g. sampling_percent 0-100),
patterns, unique candidate ids and unknown keys. Warns about placeholders and unpriced models.

Flags
  --config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>    table | json
  --no-color        Disable colours
  --help            This help

Exit codes: 0 valid (warnings allowed), 1 invalid, 2 file missing / unparsable
EOF
}

dp() { sed -E 's/\.([0-9]+)(\.|$)/[\1]\2/g; s/\.([0-9]+)(\.|$)/[\1]\2/g' <<< "$1"; }
vfail() { fail config "$(dp "$1")" "$2"; }
vwarn() { warn config "$(dp "$1")" "$2"; }

is_map() { [[ "$(cfg_kind "$1")" == "map" ]]; }
is_list() { [[ "$(cfg_kind "$1")" == "list" ]]; }
present() { cfg_has "$1" && [[ "$(cfg_kind "$1")" != "null" ]]; }

req() {  # req <key...>
  local k
  for k in "$@"; do
    if ! present "$k" || { [[ "$(cfg_kind "$k")" == "scalar" ]] && [[ -z "$(cfg_get "$k")" ]]; }; then
      vfail "$k" "required key is missing"
    fi
  done
}

allowed() {  # allowed <map path> <keys...>
  local p=$1 k; shift
  is_map "$p" || return 0
  while IFS= read -r k; do
    in_list "$k" "$@" || vfail "${p:+$p.}$k" "unknown key (not in config/umbra.schema.json)"
  done < <(cfg_children "$p")
}

enum() {  # enum <key> <values...>
  local k=$1; shift
  present "$k" || return 0
  local v; v=$(cfg_get "$k")
  in_list "$v" "$@" || vfail "$k" "invalid value '$v' (allowed: $(IFS=,; echo "$*" | sed 's/,/, /g'))"
}

numrange() {  # numrange <key> <min|-> <max|-> [int] [exclusive-min]
  local k=$1 min=$2 max=$3 kind=${4:-number} excl=${5:-}
  present "$k" || return 0
  local v; v=$(cfg_get "$k")
  if [[ "$kind" == "int" ]]; then
    is_int "$v" || { vfail "$k" "must be an integer (got '$v')"; return; }
  else
    is_number "$v" || { vfail "$k" "must be a number (got '$v')"; return; }
  fi
  if [[ "$min" != "-" ]]; then
    if [[ -n "$excl" ]]; then
      num_le "$v" "$min" && { vfail "$k" "must be greater than $min (got $v)"; return; }
    else
      num_le "$min" "$v" || { vfail "$k" "must be >= $min (got $v)"; return; }
    fi
  fi
  if [[ "$max" != "-" ]]; then
    num_le "$v" "$max" || vfail "$k" "must be <= $max (got $v)"
  fi
}

pattern() {  # pattern <key> <regex> <description>
  present "$1" || return 0
  local v; v=$(cfg_get "$1")
  [[ "$v" =~ $2 ]] || vfail "$1" "invalid value '$v' ($3)"
}

boolean() {
  present "$1" || return 0
  local v; v=$(cfg_get "$1")
  case "${v,,}" in true|false) ;; *) vfail "$1" "must be true or false (got '$v')" ;; esac
}

mapkey() { present "$1" && ! is_map "$1" && vfail "$1" "must be a mapping"; return 0; }

placeholder() {  # warn when a value still looks like <placeholder>
  present "$1" || return 0
  local v; v=$(cfg_get "$1")
  [[ "$v" == \<*\> || "$v" == "REPLACE_ME" ]] && vwarn "$1" "placeholder value '$v' - replace it before deploying"
  return 0
}

pricing() {  # pricing <model path>
  local p="$1.pricing"
  if ! present "$p"; then vfail "$p" "required key is missing"; return; fi
  if ! is_map "$p"; then vfail "$p" "must be a mapping"; return; fi
  allowed "$p" input_per_1m output_per_1m cached_input_per_1m per_hour currency
  local k
  for k in input_per_1m output_per_1m cached_input_per_1m per_hour; do numrange "$p.$k" 0 -; done
  pattern "$p.currency" '^[A-Z]{3}$' "3-letter ISO currency code"
  if ! { present "$p.input_per_1m" && present "$p.output_per_1m"; } && ! present "$p.per_hour"; then
    vfail "$p" "needs input_per_1m + output_per_1m, or per_hour"
    return
  fi
  local in out ph
  in=$(cfg_get "$p.input_per_1m" 0); out=$(cfg_get "$p.output_per_1m" 0); ph=$(cfg_get "$p.per_hour" 0)
  if is_number "$in" && is_number "$out" && is_number "$ph" && num_le "$in" 0 && num_le "$out" 0 && num_le "$ph" 0; then
    vwarn "$p" "all prices are 0 - the model is reported as unpriced"
  fi
}

dryrun() {  # dryrun <model path>
  local p="$1.dry_run"
  present "$p" || return 0
  is_map "$p" || { vfail "$p" "must be a mapping"; return; }
  allowed "$p" quality latency_ms tokens_per_second error_rate
  numrange "$p.quality" 0 1
  numrange "$p.latency_ms" 0 -
  numrange "$p.tokens_per_second" 0 - number exclusive
  numrange "$p.error_rate" 0 1
}

validate() {
  local s
  allowed "" umbra production apim candidates judge capture dispatcher evaluation
  for s in umbra production apim candidates judge capture; do
    present "$s" || vfail "$s" "required section is missing"
  done
  for s in umbra production apim judge capture dispatcher evaluation; do mapkey "$s"; done

  # umbra ---------------------------------------------------------------------------------------------------
  if is_map umbra; then
    allowed umbra environment location resource_group name_prefix subscription_id tags
    req umbra.environment umbra.location umbra.resource_group
    pattern umbra.environment '^[a-z0-9-]{1,12}$' "1-12 lowercase letters, digits or '-'"
    if present umbra.resource_group; then
      if is_map umbra.resource_group; then
        allowed umbra.resource_group create name
        req umbra.resource_group.name
        boolean umbra.resource_group.create
      else
        vfail umbra.resource_group "must be a mapping { create, name }"
      fi
    fi
    pattern umbra.name_prefix '^[a-z][a-z0-9]{2,9}$' "3-10 lowercase letters/digits, starting with a letter"
    mapkey umbra.tags
  fi

  # production ----------------------------------------------------------------------------------------------
  if is_map production; then
    allowed production type foundry_account_name foundry_resource_group project_name location create deployment_name \
      model_name model_format model_version sku capacity api_version base_url api_key_secret pricing dry_run
    req production.deployment_name production.model_name
    enum production.type foundry external
    boolean production.create
    numrange production.capacity 1 - int
    if [[ "$(cfg_get production.type foundry)" == "external" ]]; then
      req production.base_url
      pattern production.base_url '^https?://' "must start with http:// or https://"
    else
      req production.foundry_account_name production.foundry_resource_group
    fi
    pricing production
    dryrun production
  fi

  # apim ----------------------------------------------------------------------------------------------------
  if is_map apim; then
    allowed apim mode name resource_group sku sku_capacity publisher_email publisher_name api_path shadow
    req apim.mode apim.name apim.resource_group apim.api_path
    enum apim.mode existing new
    enum apim.sku Developer Basic BasicV2 Standard StandardV2 Premium Consumption
    numrange apim.sku_capacity 1 - int
    pattern apim.publisher_email '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' "must be an e-mail address"
    pattern apim.api_path '^[a-zA-Z0-9][a-zA-Z0-9/_-]*$' "letters, digits, '/', '_' or '-', no leading '/'"
    if [[ "$(cfg_get apim.mode)" == "new" ]]; then req apim.sku apim.publisher_email; fi
    if present apim.shadow; then
      if is_map apim.shadow; then
        allowed apim.shadow enabled mode sampling_percent include_operations redact_pii max_body_chars
        boolean apim.shadow.enabled
        boolean apim.shadow.redact_pii
        enum apim.shadow.mode eventhub apim-fanout
        numrange apim.shadow.sampling_percent 0 100
        numrange apim.shadow.max_body_chars 1000 180000 int
        if present apim.shadow.include_operations; then
          if ! is_list apim.shadow.include_operations || (( $(cfg_len apim.shadow.include_operations) < 1 )); then
            vfail apim.shadow.include_operations "must be a non-empty list"
          fi
        fi
      else
        vfail apim.shadow "must be a mapping"
      fi
    fi
  fi

  # candidates ----------------------------------------------------------------------------------------------
  local n i p id type k
  local -A deps=()
  [[ "$(cfg_get production.type foundry)" == "foundry" ]] &&
    deps["$(cfg_get production.foundry_account_name)/$(cfg_get production.deployment_name)"]=production
  local -A seen=()
  if present candidates; then
    if ! is_list candidates; then
      vfail candidates "must be a list"
    else
      n=$(cand_count)
      (( n < 1 )) && vfail candidates "at least one candidate is required"
      for ((i = 0; i < n; i++)); do
        p="candidates.$i"
        if ! is_map "$p"; then vfail "$p" "must be a mapping"; continue; fi
        allowed "$p" id type enabled display_name model base_url api_key_secret auth foundry_account_name \
          foundry_resource_group project_name location deployment_name model_name create model_format model_version \
          sku capacity api_version timeout_seconds retries max_concurrency min_max_tokens drop_params request_overrides \
          pricing dry_run marketplace account_id
        req "$p.id" "$p.type"
        id=$(cfg_get "$p.id"); type=$(cfg_get "$p.type")
        pattern "$p.id" '^[a-z0-9][a-z0-9-]{0,39}$' "1-40 lowercase letters, digits or '-'"
        if [[ -n "$id" ]]; then
          if [[ -n "${seen[$id]+x}" ]]; then vfail "$p.id" "duplicate candidate id '$id'"; fi
          seen[$id]=1
        fi
        enum "$p.type" "${CANDIDATE_TYPES[@]}"
        boolean "$p.enabled"; boolean "$p.create"
        pattern "$p.base_url" '^https?://' "must start with http:// or https://"
        enum "$p.sku" Standard GlobalStandard DataZoneStandard ProvisionedManaged GlobalProvisionedManaged \
          DataZoneProvisionedManaged GlobalBatch
        numrange "$p.capacity" 1 - int
        numrange "$p.timeout_seconds" 1 600
        numrange "$p.retries" 0 10 int
        numrange "$p.max_concurrency" 1 256 int
        numrange "$p.min_max_tokens" 0 - int
        if present "$p.drop_params" && ! is_list "$p.drop_params"; then vfail "$p.drop_params" "must be a list"; fi
        mapkey "$p.request_overrides"
        if present "$p.auth"; then
          if is_map "$p.auth"; then
            allowed "$p.auth" header secret prefix
            req "$p.auth.header"
          else
            enum "$p.auth" managed_identity key none
          fi
        fi
        if present "$p.marketplace"; then
          if is_map "$p.marketplace"; then
            allowed "$p.marketplace" publisher offer plan
            req "$p.marketplace.publisher" "$p.marketplace.offer" "$p.marketplace.plan"
          else
            vfail "$p.marketplace" "must be a mapping { publisher, offer, plan }"
          fi
        fi
        case "$type" in
          foundry|fireworks-foundry|baseten-foundry)
            req "$p.deployment_name" "$p.model_name"
            if [[ -z "$(cand_account "$i")" || -z "$(cand_rg "$i")" ]]; then
              vfail "$p.foundry_account_name" "required (with foundry_resource_group) when production is not type foundry"
            fi
            for k in base_url model; do
              present "$p.$k" && vwarn "$p.$k" "ignored for type $type (called through the Foundry deployment)"
            done ;;
          custom-foundry)
            if present "$p.base_url"; then req "$p.model"
            else
              req "$p.deployment_name"
              [[ -z "$(cand_account "$i")" ]] && vfail "$p.foundry_account_name" "required when production is not type foundry"
            fi ;;
          external) req "$p.base_url" "$p.model" ;;
        esac
        if [[ "$type" == "custom-foundry" || "$type" == "external" ]]; then
          if [[ "$(cfg_bool "$p.create" false)" == true ]]; then
            vfail "$p.create" "create: true applies only to foundry / fireworks-foundry / baseten-foundry (type $type is never created)"
          fi
          for k in project_name location model_format model_version sku capacity; do
            present "$p.$k" && vwarn "$p.$k" "ignored for type $type (never created)"
          done
        fi
        if cand_enabled "$i" && cand_is_provisioned "$i" && [[ -n "$(cand_get "$i" deployment_name)" ]]; then
          local dkey="$(cand_account "$i")/$(cand_get "$i" deployment_name)"
          if [[ -n "${deps[$dkey]+x}" ]]; then vfail "$p.deployment_name" "deployment $dkey is already used by ${deps[$dkey]}"; fi
          deps[$dkey]=$id
        fi
        placeholder "$p.model"; placeholder "$p.base_url"; placeholder "$p.deployment_name"
        pricing "$p"
        dryrun "$p"
      done
    fi
  fi

  # judge ---------------------------------------------------------------------------------------------------
  if is_map judge; then
    allowed judge type foundry_account_name foundry_resource_group project_name location create deployment_name \
      model_name model_format model_version sku capacity model endpoint api_version api_key_env \
      embeddings_deployment rubric temperature workers pricing
    present judge.pricing && pricing judge
    req judge.type
    enum judge.type foundry azure openai mock
    boolean judge.create
    numrange judge.capacity 1 - int
    enum judge.sku Standard GlobalStandard DataZoneStandard ProvisionedManaged GlobalProvisionedManaged \
      DataZoneProvisionedManaged GlobalBatch
    if [[ "$(cfg_get judge.type)" == "foundry" ]]; then
      [[ -z "$(judge_account)" || -z "$(judge_rg)" ]] &&
        vfail judge.foundry_account_name "required (with foundry_resource_group) when production is not type foundry"
    else
      for k in foundry_resource_group project_name location create model_name model_format model_version sku capacity; do
        present "judge.$k" && vwarn "judge.$k" "only used with judge.type foundry"
      done
    fi
    numrange judge.temperature 0 2
    numrange judge.workers 1 - int
    case "$(cfg_get judge.type)" in
      foundry|azure) req judge.deployment_name ;;
      openai) req judge.endpoint ;;
    esac
    local rub
    rub=$(cfg_get judge.rubric)
    if [[ -n "$rub" ]]; then
      [[ "$rub" != /* ]] && rub="$UMBRA_ROOT/$rub"
      [[ -f "$rub" ]] || vwarn judge.rubric "rubric file not found: $(cfg_get judge.rubric)"
    fi
    if [[ "$(cfg_get judge.type)" == "foundry" && -n "$(cfg_get judge.deployment_name)" &&
          "$(cfg_get judge.deployment_name)" == "$(cfg_get production.deployment_name)" &&
          "$(cfg_get judge.foundry_account_name "$(cfg_get production.foundry_account_name)")" == "$(cfg_get production.foundry_account_name)" ]]; then
      vwarn judge.deployment_name "judge uses the production deployment - use a different model to limit self-preference bias"
    fi
  fi

  # capture -------------------------------------------------------------------------------------------------
  if is_map capture; then
    allowed capture sink retention_days results_store event_hub
    req capture.sink
    enum capture.sink eventhub storage appinsights
    numrange capture.retention_days 1 365 int
    enum capture.results_store blob cosmos table
    if present capture.event_hub; then
      if is_map capture.event_hub; then
        allowed capture.event_hub sku partitions name
        enum capture.event_hub.sku Basic Standard Premium
        numrange capture.event_hub.partitions 1 32 int
      else
        vfail capture.event_hub "must be a mapping"
      fi
    fi
  fi

  # dispatcher / evaluation ---------------------------------------------------------------------------------
  if is_map dispatcher; then
    allowed dispatcher hosting default_timeout_seconds default_retries default_max_concurrency stream image
    enum dispatcher.hosting function containerapp_job
    numrange dispatcher.default_timeout_seconds 1 -
    numrange dispatcher.default_retries 0 - int
    numrange dispatcher.default_max_concurrency 1 - int
    boolean dispatcher.stream
  fi
  if is_map evaluation; then
    allowed evaluation monthly_requests output_dir
    if present evaluation.monthly_requests && [[ "$(cfg_get evaluation.monthly_requests)" != "auto" ]]; then
      numrange evaluation.monthly_requests 1 - int
    fi
  fi
}

main() {
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    if umbra_common_flag "$@"; then shift "$UMBRA_SHIFT"; continue; fi
    die_usage "unknown argument: $1"
  done
  umbra_setup "config validate"
  section "Configuration $UMBRA_CONFIG_PATH"
  cfg_load
  validate
  if (( $(count_status FAIL) == 0 )); then
    local n i types="" t
    n=$(cand_count)
    for ((i = 0; i < n; i++)); do
      t=$(cand_get "$i" type)
      [[ ",$types," == *",$t,"* ]] || types+="${types:+,}$t"
    done
    pass config "schema" "configuration is valid: $n candidate(s) (${types//,/, }), apim.mode $(cfg_get apim.mode), shadow.mode $(cfg_get apim.shadow.mode eventhub)"
  fi
  umbra_finish
}

main "$@"
