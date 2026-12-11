#!/usr/bin/env bash
# umbra policy render - renders the APIM policy XML templates of infra/terraform/policies with every
# placeholder substituted from the configuration (reference render_policies.py equivalent), checks that the
# result is well-formed and that <backend> holds a single policy, so the files can be pasted into an existing APIM.
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh policy render [--mode eventhub|apim-fanout] [--out <dir>] [--config <file>] [--output table|json]

Renders infra/terraform/policies/*.xml (env UMBRA_POLICY_DIR overrides the source directory):
  __PRODUCTION_BACKEND_ID__  -> umbra-production
  __CANDIDATE_CALLS__        -> eventhub: a comment (the Shadow Dispatcher calls the candidates)
                                apim-fanout: one send-one-way-request per enabled candidate
                                (umbra-candidate-call.xml: __CANDIDATE_ID__, __PROVIDER_TYPE__, __MODEL__,
                                __TIMEOUT__, __CANDIDATES_PATH__, __OVERRIDES_B64__, __MIN_MAX_TOKENS__)
  __AUTH_CHOOSE__            -> one <when> per candidate (managed identity for Foundry, Key Vault backed
                                named value umbra-cand-<id>-key in the configured header otherwise)
APIM named values ({{umbra-...}}) are kept: Terraform creates them. Each output is checked: no placeholder left,
well-formed XML once the C# policy expressions are blanked, single policy inside <backend>.

Flags
  --mode <mode>     eventhub | apim-fanout (default apim.shadow.mode)
  --out <dir>       Output directory (default .umbra/policies/<mode>)
  --config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>    table | json
  --no-color        Disable colours
  --help            This help

Exit codes: 0 rendered and valid, 1 invalid output, 2 templates / config missing
EOF
}

xml_escape() {
  local s=$1
  s=${s//&/&amp;}; s=${s//</&lt;}; s=${s//>/&gt;}; s=${s//\"/&quot;}
  printf '%s' "$s"
}

render_calls() {  # -> CALLS (apim-fanout)
  local tpl_file="$POLDIR/umbra-candidate-call.xml" tpl i n id type model timeout json b64 floor t base
  CALLS=""
  [[ -f "$tpl_file" ]] || { fail policy "candidate template" "missing $tpl_file"; return 1; }
  tpl=$(<"$tpl_file")
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    cand_enabled "$i" || continue
    id=$(cand_get "$i" id); type=$(cand_get "$i" type)
    if cand_is_foundry "$i"; then model=$(cand_get "$i" deployment_name); else model=$(cand_get "$i" model); fi
    timeout=$(cand_get "$i" timeout_seconds "$(cfg_get dispatcher.default_timeout_seconds 120)"); timeout=${timeout%%.*}
    if [[ "$(cfg_kind "candidates.$i.request_overrides")" == "map" ]]; then json=$(cfg_to_json "candidates.$i.request_overrides"); else json="{}"; fi
    b64=$(printf '%s' "$json" | base64 | tr -d '\n')
    floor=$(cand_get "$i" min_max_tokens 0)
    base=$(cand_get "$i" base_url)
    if [[ "$base" == http://* ]]; then
      warn policy "candidate $id" "base_url is plain http - APIM backends should use https"
    fi
    model=${model//\\/\\\\}; model=${model//\"/\\\"}
    t=$tpl
    t=${t//__CANDIDATE_ID__/"$id"}
    t=${t//__PROVIDER_TYPE__/"$type"}
    t=${t//__MODEL__/"$(xml_escape "$model")"}
    t=${t//__TIMEOUT__/"$timeout"}
    t=${t//__CANDIDATES_PATH__/"$API_PATH-candidates"}
    t=${t//__OVERRIDES_B64__/"$b64"}
    t=${t//__MIN_MAX_TOKENS__/"$floor"}
    CALLS+="$t"$'\n'
  done
  CALLS=${CALLS%$'\n'}
}

render_auth() {  # -> AUTH (<when> blocks)
  local i n id header prefix authmode cond
  AUTH=""
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    cand_enabled "$i" || continue
    id=$(cand_get "$i" id)
    cond="@(context.Variables.GetValueOrDefault<string>(\"umbraCandidateId\", \"\") == \"$id\")"
    AUTH+=$'\t\t\t'"<when condition=\"$cond\">"$'\n'
    if cand_is_foundry "$i"; then
      AUTH+=$'\t\t\t\t''<authentication-managed-identity resource="https://cognitiveservices.azure.com" />'$'\n'
    else
      header=$(cand_auth_header "$i"); prefix=$(cand_auth_prefix "$i")
      authmode=$(cand_get "$i" auth); [[ "$(cfg_kind "candidates.$i.auth")" == "map" ]] && authmode=""
      if [[ "${header,,}" == "none" || "$authmode" == "none" ]]; then
        AUTH+=$'\t\t\t\t''<set-header name="Authorization" exists-action="delete" />'$'\n'
      else
        AUTH+=$'\t\t\t\t'"<set-header name=\"$(xml_escape "$header")\" exists-action=\"override\">"$'\n'
        AUTH+=$'\t\t\t\t\t'"<value>$(xml_escape "$prefix"){{umbra-cand-$id-key}}</value>"$'\n'
        AUTH+=$'\t\t\t\t''</set-header>'$'\n'
      fi
    fi
    AUTH+=$'\t\t\t''</when>'$'\n'
  done
  AUTH+=$'\t\t\t''<otherwise>'$'\n'$'\t\t\t\t''<return-response><set-status code="404" reason="Unknown UMBRA candidate" /></return-response>'$'\n'$'\t\t\t''</otherwise>'
}

main() {
  local mode="" out=""
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode) need_value "$@"; mode=$2; shift 2 ;;
      --out) need_value "$@"; out=$2; shift 2 ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "policy render"
  cfg_load
  [[ -z "$mode" ]] && mode=$(cfg_get apim.shadow.mode eventhub)
  case "$mode" in eventhub|apim-fanout) ;; *) die_usage "--mode must be eventhub or apim-fanout" ;; esac
  POLDIR=${UMBRA_POLICY_DIR:-$UMBRA_ROOT/infra/terraform/policies}
  [[ -z "$out" ]] && out="$UMBRA_STATE_DIR/policies/$mode"
  out=$(abs_path "$out")
  API_PATH=$(cfg_get apim.api_path umbra/openai)
  section "Render APIM policies ($mode)"
  if [[ ! -d "$POLDIR" ]] || ! compgen -G "$POLDIR/*.xml" >/dev/null; then
    prereq_fail "policies" "no policy templates in $POLDIR"
  fi
  mkdir -p "$out"

  CALLS=""; AUTH=""
  if [[ "$mode" == "apim-fanout" ]]; then
    render_calls
    render_auth
  else
    CALLS=$'\t\t\t\t\t''<!-- shadow.mode eventhub: the request is logged to Event Hubs by umbra-capture-log and the UMBRA Shadow Dispatcher calls the candidates -->'
  fi

  add_table "Rendered policies ($mode)" "File" "Placeholders" "XML" "Backend policies"
  local f name text left xmlok be nv="" all=""
  for f in "$POLDIR"/*.xml; do
    name=$(basename "$f")
    [[ "$name" == "umbra-candidate-call.xml" ]] && continue
    if [[ "$name" == "umbra-candidates-api-policy.xml" && "$mode" != "apim-fanout" ]]; then
      info policy "$name" "not used in eventhub mode - skipped"
      continue
    fi
    text=$(<"$f")
    text=${text//__PRODUCTION_BACKEND_ID__/umbra-production}
    text=${text//__CANDIDATE_CALLS__/"$CALLS"}
    text=${text//__AUTH_CHOOSE__/"$AUTH"}
    printf '%s\n' "$text" > "$out/$name"
    all+="$text"
    xml_strip_comments "$text"
    left=$(grep -oE '__[A-Z][A-Z0-9_]*__' <<< "$XC" | LC_ALL=C sort -u | tr '\n' ' ')
    left=${left% }
    xml_strip_expressions "$text"
    if xml_check "$XS"; then xmlok=ok; else xmlok="invalid: $XML_ERR"; fi
    be=$(xml_backend_count "$XS")
    add_row "$name" "${left:-none}" "$xmlok" "$be"
    if [[ -n "$left" ]]; then
      fail policy "$name" "placeholders left: $left"
    elif [[ "$xmlok" != "ok" ]]; then
      fail policy "$name" "not well-formed XML ($XML_ERR)"
    elif (( be > 1 )); then
      fail policy "$name" "<backend> holds $be policies - APIM allows a single policy there"
    else
      pass policy "$name" "$out/$name"
    fi
  done
  nv=$(grep -oE '\{\{[a-zA-Z0-9-]+\}\}' <<< "$all" | LC_ALL=C sort -u | tr '\n' ' ')
  info policy "named values" "referenced (created by Terraform): ${nv:-none}"
  info policy "paste" "fragments -> APIM > Policy fragments (umbra-shadow-capture, umbra-capture-log, umbra-capture-error); existing-api-snippet.xml -> your LLM API policy"
  umbra_finish
}

main "$@"
