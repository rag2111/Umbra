#!/usr/bin/env bash
# umbra pricing update - official Azure retail prices (Azure Retail Prices API) of the Foundry models used by
# production, the Foundry candidates and the judge, written into the configuration file (comments preserved).
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ./umbra.sh pricing update [--dry-run] [--config <file>] [--output table|json]

Looks up the official pay-as-you-go token prices of the Foundry models used by
  production (type foundry), candidates of type foundry / fireworks-foundry / baseten-foundry, and the judge
  (type foundry)
in the Azure Retail Prices API (GET https://prices.azure.com/api/retail/prices, serviceName 'Foundry Models', the
region of the Foundry account - existing, or the location deploy creates it in -, currency
production.pricing.currency, default USD) and writes input_per_1m, output_per_1m and cached_input_per_1m into the
pricing block of each of them in the configuration file. Comments, layout and the other pricing keys are kept;
a judge without a pricing block gets one (informational: the judge cost is not part of candidate savings).
Meters are matched on the catalog model name (and the version, e.g. 2024-11-20 -> 1120, from model_version, the
existing deployment or the catalog default), the deployment type of the sku (GlobalStandard -> global,
DataZoneStandard -> data zone, Standard -> regional) and the token kind; batch, fine-tuning, audio, realtime and
hosting meters are ignored. A missing cached-input price leaves cached_input_per_1m unchanged.
Skipped (INFO): custom-foundry and external candidates, provisioned / batch SKUs, pricing with per_hour.
Not found in the price list (WARN): the entry is left unchanged.

Flags
  --dry-run         Show official vs configured prices without writing the file
  --config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  --output <fmt>    table | json
  --no-color        Disable colours
  --help            This help

Exit codes: 0 OK (warnings allowed), 1 price list unreachable / file not updated, 2 az missing / invalid usage
EOF
}

PRICES_URL=https://prices.azure.com/api/retail/prices
declare -A _PRICES=() _PRICES_ERR=()

# prices_load <region> <currency> -> PRICE_ROWS: "desc|kind|type|per_1m|effective" (classified, usable meters only)
prices_load() {
  local key="$1|$2" skip=0 rows line n
  if [[ -z "${_PRICES[$key]+x}" ]]; then
    rows=""; _PRICES_ERR[$key]=""
    while :; do
      if ! az_run rest --skip-authorization-header --method get --url "$PRICES_URL" --uri-parameters \
        "\$filter=serviceName eq 'Foundry Models' and armRegionName eq '$1' and type eq 'Consumption'" \
        "currencyCode=$2" "\$skip=$skip" \
        --query "Items[].[meterName, unitOfMeasure, to_string(retailPrice), effectiveStartDate]" -o tsv; then
        _PRICES_ERR[$key]=$(az_err_summary)
        break
      fi
      n=0
      while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        ((n++))
        price_classify "$line" && rows+="$PC_ROW"$'\n'
      done <<< "$AZ_OUT"
      (( n < 1000 )) && break
      skip=$((skip + n))
    done
    _PRICES[$key]=$rows
  fi
  PRICES_ERROR=${_PRICES_ERR[$key]}
  PRICE_ROWS=${_PRICES[$key]}
  [[ -z "$PRICES_ERROR" ]]
}

# price_classify <tsv: meterName unit price effective> -> PC_ROW, returns 1 for meters that are not token prices of
# a serverless deployment (batch, fine-tuning, audio, realtime, hosting, provisioned, pages ...)
price_classify() {
  split_tsv "$1"
  local meter=${F[0]} unit=${F[1]} price=${F[2]} eff=${F[3]:-} t kind="" type="" desc="" data=0 zone=0 mult
  case "$(lower "$unit")" in 1k) mult=1000 ;; 1m) mult=1 ;; *) return 1 ;; esac
  [[ "$(lower "$meter")" == *tokens* ]] || return 1
  local -a toks=()
  read -r -a toks <<< "$(lower "$meter" | tr -- '-_' '  ')"
  for t in "${toks[@]}"; do
    case "$t" in
      batch|ft|training|trng|hosting|hstng|aud|audio|rt|realtime|transcribe|tts|image|img|mm|grdr|mdl|dev|provisioned|pages|tkn|ptu|pp) return 1 ;;
      cached|cchd|cache|cd|ch|cachd) kind=cached ;;
      inp|input|in|inpt) [[ "$kind" == cached ]] || kind=input ;;
      outp|output|opt|out|outpt) kind=output ;;
      glbl|global|gl) type=global ;;
      dz|dzone|dzn) type=datazone ;;
      regnl|regional|rgnl) type=regional ;;
      data) data=1 ;;
      zone) zone=1 ;;
      tokens|1m|1k|"") ;;
      *) desc+=$t ;;
    esac
  done
  (( data && zone )) && type=datazone
  [[ -z "$kind" || -z "$desc" ]] && return 1
  PC_ROW="$desc|$kind|$type|$(num_calc "$price * $mult")|$eff"
}

model_norm() { lower "$1" | tr -d -- '-_ '; }

price_fmt() {  # 2.5 -> 2.50, 0.075 -> 0.075, 10 -> 10.00
  awk -v v="$1" 'BEGIN { s = sprintf("%.6f", v); sub(/0+$/, "", s); split(s, p, "."); while (length(p[2]) < 2) p[2] = p[2] "0"; print p[1] "." p[2] }'
}

# price_match <model> <version> <deployment type> -> PM_IN PM_OUT PM_CACHED PM_DESC PM_NOTE (empty = not found)
# Meter names abbreviate the catalog names: try the name with the version tag (2024-11-20 -> 1120), the plain name,
# then without the B10- / Mistral- prefix and the -Instruct suffix; with no usable version, the latest dated meter.
price_match() {
  local model=$1 version=$2 want=$3 base tag d desc kind type price eff v
  PM_IN=""; PM_OUT=""; PM_CACHED=""; PM_DESC=""; PM_NOTE=""
  base=$(model_norm "$model")
  tag=""
  [[ "$version" =~ ^[0-9]{4}-([0-9]{2})-([0-9]{2})$ ]] && tag="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  local -a names=("$base") tries=()
  v=${base#b10}; v=${v#mistral}; v=${v%instruct}
  [[ "$v" != "$base" ]] && names+=("$v")
  for v in "${names[@]}"; do [[ -n "$tag" ]] && tries+=("$v$tag"); tries+=("$v"); done
  if [[ -z "$tag" ]]; then  # unknown version: newest dated variant (name + MMDD)
    local latest="" latest_eff=""
    while IFS='|' read -r desc kind type price eff; do
      for v in "${names[@]}"; do
        [[ "$desc" =~ ^${v//./\\.}[0-9]{4}$ && "$eff" > "$latest_eff" ]] && { latest=$desc; latest_eff=$eff; }
      done
    done <<< "$PRICE_ROWS"
    [[ -n "$latest" ]] && tries+=("$latest")
  fi
  for d in "${tries[@]}"; do
    local -A best_p=() best_e=()
    while IFS='|' read -r desc kind type price eff; do
      [[ "$desc" == "$d" ]] || continue
      # deployment type: exact, or a meter without one (single-tier price lists) for global deployments
      if [[ "$type" == "$want" ]]; then :
      elif [[ -z "$type" && "$want" == global ]]; then type="$want-default"
      else continue; fi
      local k="$kind|$type"
      if [[ -z "${best_e[$k]+x}" || "$eff" > "${best_e[$k]}" ]]; then best_e[$k]=$eff; best_p[$k]=$price; fi
    done <<< "$PRICE_ROWS"
    local tk
    for kind in input output cached; do
      for tk in "$kind|$want" "$kind|$want-default"; do
        [[ -n "${best_p[$tk]+x}" ]] || continue
        case $kind in input) PM_IN=${best_p[$tk]} ;; output) PM_OUT=${best_p[$tk]} ;; cached) PM_CACHED=${best_p[$tk]} ;; esac
        break
      done
    done
    unset best_p best_e
    if [[ -n "$PM_IN" && -n "$PM_OUT" ]]; then
      PM_DESC=$d
      [[ -z "$tag" && "$d" == "${tries[-1]}" && "$d" =~ [0-9]{4}$ && ! " ${names[*]} " == *" $d "* ]] && PM_NOTE="version unknown - newest priced version ($d) used"
      return 0
    fi
    PM_IN=""; PM_OUT=""; PM_CACHED=""
  done
  return 1
}

sku_type() {  # sku -> global | datazone | regional | "" (no token price: provisioned, batch)
  case "$1" in
    GlobalStandard) printf 'global' ;;
    DataZoneStandard) printf 'datazone' ;;
    Standard) printf 'regional' ;;
    *) printf '' ;;
  esac
}

# ----------------------------------------------------------------------------------------------------------
# YAML text edit of one pricing block (L = file lines)
# ----------------------------------------------------------------------------------------------------------
_indent() { local x=${1%%[![:space:]]*}; printf '%s' "${#x}"; }
_is_content() { [[ -n "${1//[[:space:]]/}" && ! "$1" =~ ^[[:space:]]*# ]]; }

# block_range <section> -> BS (first line), BE (exclusive end), BIND (indent of the keys inside the block)
# section: production | judge | candidates.<id>
block_range() {
  local sec=$1 i n=${#L[@]} cs=-1 id re
  BS=-1; BE=$n; BIND=2
  if [[ "$sec" == candidates.* ]]; then
    id=${sec#candidates.}
    for ((i = 0; i < n; i++)); do [[ "${L[i]}" =~ ^candidates:[[:space:]]*(#.*)?$ ]] && { cs=$i; break; }; done
    (( cs < 0 )) && return 1
    re='^([[:space:]]*)-[[:space:]]+(.*)$'
    local ce=$n item_ind=""
    for ((i = cs + 1; i < n; i++)); do [[ "${L[i]}" =~ ^[^[:space:]#] ]] && { ce=$i; break; }; done
    local -a starts=()
    for ((i = cs + 1; i < ce; i++)); do
      if [[ "${L[i]}" =~ $re ]]; then
        [[ -z "$item_ind" ]] && item_ind=${BASH_REMATCH[1]}
        [[ "${BASH_REMATCH[1]}" == "$item_ind" ]] && starts+=("$i")
      fi
    done
    local j s e idre='^[[:space:]]*(-[[:space:]]+)?id:[[:space:]]*["'"'"']?([a-z0-9-]+)["'"'"']?[[:space:]]*(#.*)?$'
    for ((j = 0; j < ${#starts[@]}; j++)); do
      s=${starts[j]}; if (( j + 1 < ${#starts[@]} )); then e=${starts[j+1]}; else e=$ce; fi
      for ((i = s; i < e; i++)); do
        if [[ "${L[i]}" =~ $idre && "${BASH_REMATCH[2]}" == "$id" ]]; then
          BS=$s; BE=$e; BIND=$(( ${#item_ind} + 2 ))
          return 0
        fi
      done
    done
    return 1
  fi
  for ((i = 0; i < n; i++)); do [[ "${L[i]}" =~ ^$sec:[[:space:]]*(#.*)?$ ]] && { BS=$i; break; }; done
  (( BS < 0 )) && return 1
  for ((i = BS + 1; i < n; i++)); do [[ "${L[i]}" =~ ^[^[:space:]#] ]] && { BE=$i; break; }; done
  for ((i = BS + 1; i < BE; i++)); do _is_content "${L[i]}" && { BIND=$(_indent "${L[i]}"); break; }; done
  return 0
}

# pricing_set <section> <in> <out> <cached|""> -> edits L
pricing_set() {
  local sec=$1 vin=$2 vout=$3 vcached=$4 i pl=-1 last=-1 pad
  block_range "$sec" || return 1
  printf -v pad '%*s' "$BIND" ''
  for ((i = BS; i < BE; i++)); do
    _is_content "${L[i]}" && last=$i
    [[ "${L[i]}" =~ ^${pad}(-[[:space:]]+)?pricing:(.*)$ ]] && pl=$i
  done
  local -a keys=(input_per_1m output_per_1m cached_input_per_1m) vals=("$vin" "$vout" "$vcached")
  if (( pl < 0 )); then  # no pricing block: add one after the last line of the section
    local flow="input_per_1m: $vin, output_per_1m: $vout"
    [[ -n "$vcached" ]] && flow+=", cached_input_per_1m: $vcached"
    L=("${L[@]:0:last+1}" "${pad}pricing: { $flow }" "${L[@]:last+1}")
    return 0
  fi
  local rest=${L[pl]#*pricing:} body comment="" k v
  if [[ "$rest" =~ ^[[:space:]]*\{([^}]*)\}([[:space:]]*#.*)?[[:space:]]*$ ]]; then  # flow map
    body=${BASH_REMATCH[1]}; comment=${BASH_REMATCH[2]:-}
    local -a pk=() pv=() parts=()
    local p
    IFS=',' read -r -a parts <<< "$body"
    for p in "${parts[@]}"; do
      p=$(trim "$p"); [[ -z "$p" ]] && continue
      pk+=("$(trim "${p%%:*}")"); pv+=("$(trim "${p#*:}")")
    done
    local j found
    for j in 0 1 2; do
      [[ -z "${vals[j]}" ]] && continue
      found=0
      for i in "${!pk[@]}"; do [[ "${pk[i]}" == "${keys[j]}" ]] && { pv[i]=${vals[j]}; found=1; }; done
      if (( ! found )); then  # keep the token keys together, before currency / others
        local -a nk=() nv=() ins=0
        for i in "${!pk[@]}"; do
          if (( ! ins )) && ! in_list "${pk[i]}" input_per_1m output_per_1m cached_input_per_1m; then
            nk+=("${keys[j]}"); nv+=("${vals[j]}"); ins=1
          fi
          nk+=("${pk[i]}"); nv+=("${pv[i]}")
        done
        (( ins )) || { nk+=("${keys[j]}"); nv+=("${vals[j]}"); }
        pk=("${nk[@]}"); pv=("${nv[@]}")
      fi
    done
    local out=""
    for i in "${!pk[@]}"; do out+="${out:+, }${pk[i]}: ${pv[i]}"; done
    L[pl]="${L[pl]%%pricing:*}pricing: { $out }$comment"
    return 0
  fi
  # block map: children with a deeper indent
  local cind=$((BIND + 2)) cend=$pl j cl
  for ((i = pl + 1; i < BE; i++)); do
    _is_content "${L[i]}" || continue
    (( $(_indent "${L[i]}") > BIND )) || break
    (( cend == pl )) && cind=$(_indent "${L[i]}")
    cend=$i
  done
  local cpad; printf -v cpad '%*s' "$cind" ''
  for j in 0 1 2; do
    [[ -z "${vals[j]}" ]] && continue
    cl=-1
    for ((i = pl + 1; i <= cend; i++)); do
      [[ "${L[i]}" =~ ^${cpad}${keys[j]}:([[:space:]]*)([^#[:space:]]*)(.*)$ ]] && { cl=$i; break; }
    done
    if (( cl >= 0 )); then
      L[cl]="${cpad}${keys[j]}:${BASH_REMATCH[1]}${vals[j]}${BASH_REMATCH[3]}"
    else
      local at=$cend
      for ((i = pl + 1; i <= cend; i++)); do
        [[ "${L[i]}" =~ ^${cpad}(input_per_1m|output_per_1m|cached_input_per_1m): ]] && at=$i
      done
      L=("${L[@]:0:at+1}" "${cpad}${keys[j]}: ${vals[j]}" "${L[@]:at+1}")
      (( cend++ ))
    fi
  done
}

main() {
  local dry=0
  umbra_normalize_args "$@"
  set -- "${UMBRA_ARGS[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      update) shift ;;
      --dry-run) dry=1; shift ;;
      *) umbra_common_flag "$@" || die_usage "unknown argument: $1"; shift "$UMBRA_SHIFT" ;;
    esac
  done
  umbra_setup "pricing update"
  cfg_load
  section "Official Foundry prices ($UMBRA_CONFIG_PATH)"
  require_az_cli

  local currency
  currency=$(cfg_get production.pricing.currency USD)
  # targets: section | label | model | version | sku | account | rg | location | deployment | format
  local -a T=()
  local i n id t
  if [[ "$(cfg_get production.type foundry)" == "foundry" ]]; then
    T+=("production|production|$(cfg_get production.model_name)|$(cfg_get production.model_version)|$(cfg_get production.sku GlobalStandard)|$(cfg_get production.foundry_account_name)|$(cfg_get production.foundry_resource_group)|$(production_location)|$(cfg_get production.deployment_name)|$(cfg_get production.model_format OpenAI)")
  else
    info pricing "production" "type external - not a Foundry model, pricing left unchanged"
  fi
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    id=$(cand_get "$i" id); t=$(cand_get "$i" type)
    if cand_is_provisioned "$i"; then
      T+=("candidates.$id|candidate $id|$(cand_get "$i" model_name)|$(cand_get "$i" model_version)|$(cand_get "$i" sku GlobalStandard)|$(cand_account "$i")|$(cand_rg "$i")|$(cand_location "$i")|$(cand_get "$i" deployment_name)|$(cand_format "$i")")
    else
      info pricing "candidate $id" "type $t - no official Foundry price list, pricing left unchanged"
    fi
  done
  if [[ "$(cfg_get judge.type)" == "foundry" ]]; then
    local jdep
    jdep=$(cfg_get judge.deployment_name)
    T+=("judge|judge|$(cfg_get judge.model_name "$(cfg_get judge.model "$jdep")")|$(cfg_get judge.model_version)|$(cfg_get judge.sku GlobalStandard)|$(judge_account)|$(judge_rg)|$(cfg_get judge.location "$(production_location)")|$jdep|$(cfg_get judge.model_format OpenAI)")
  else
    info pricing "judge" "type $(cfg_get judge.type mock) - not a Foundry model, no pricing"
  fi

  add_table "Official prices per 1M tokens ($currency)" "Model" "Used by" "Region" "Type" "Input" "Cached input" "Output" "Result"
  local -a edits=()
  local entry sec label model ver sku acct rg loc dep fmt want path region cur_in cur_out cur_c changed
  for entry in "${T[@]}"; do
    IFS='|' read -r sec label model ver sku acct rg loc dep fmt <<< "$entry"
    if [[ "$sec" == candidates.* ]]; then path="candidates.$(cand_index "${sec#candidates.}")"; else path=$sec; fi
    if [[ -n "$(cfg_get "$path.pricing.per_hour")" ]]; then
      info pricing "$label" "pricing uses per_hour (fixed cost) - left unchanged"; continue
    fi
    want=$(sku_type "$sku")
    if [[ -z "$want" ]]; then
      info pricing "$label" "sku $sku has no pay-as-you-go token price - left unchanged"; continue
    fi
    [[ -z "$model" ]] && { warn pricing "$label" "no model_name - left unchanged"; continue; }
    region=""
    [[ -n "$acct" && -n "$rg" ]] && region=$(account_location "$acct" "$rg")
    [[ -z "$region" ]] && region=$loc
    region=$(lower "$region")
    # version: configured, else the deployed one, else the catalog default
    if [[ -z "$ver" && -n "$acct" && -n "$dep" ]] &&
      az_run cognitiveservices account deployment show -n "$acct" -g "$rg" --deployment-name "$dep" --query properties.model.version -o tsv; then
      ver=${AZ_OUT%$'\n'}
    fi
    if [[ -z "$ver" ]] && catalog_load "$region"; then
      local row best=""
      for row in "${CATALOG_ROWS[@]}"; do
        split_tsv "$row"
        [[ "$(lower "${F[1]}")" == "$(lower "$model")" && ( -z "$fmt" || "$(lower "${F[0]}")" == "$(lower "$fmt")" ) ]] || continue
        if [[ "$(lower "${F[4]}")" == "true" ]]; then best=${F[2]}; break; fi
        [[ -z "$best" || "${F[2]}" > "$best" ]] && best=${F[2]}
      done
      ver=$best
    fi
    if ! prices_load "$region" "$currency"; then
      fail pricing "$label" "could not read the Azure price list for $region: $PRICES_ERROR"
      continue
    fi
    if ! price_match "$model" "$ver" "$want"; then
      warn pricing "$label" "no official $want price for $model${ver:+ $ver} in $region - left unchanged"
      add_row "$model${ver:+ $ver}" "$label" "$region" "$want" "-" "-" "-" "not found"
      continue
    fi
    [[ -n "$PM_NOTE" ]] && warn pricing "$label" "$PM_NOTE - set model_version to pin it"
    local pin pout pc
    pin=$(price_fmt "$PM_IN"); pout=$(price_fmt "$PM_OUT"); pc=""
    [[ -n "$PM_CACHED" ]] && pc=$(price_fmt "$PM_CACHED")
    cur_in=$(cfg_get "$path.pricing.input_per_1m"); cur_out=$(cfg_get "$path.pricing.output_per_1m")
    cur_c=$(cfg_get "$path.pricing.cached_input_per_1m")
    changed=0
    [[ -z "$cur_in" ]] || ! num_le "$cur_in" "$pin" || ! num_le "$pin" "$cur_in" && changed=1
    [[ -z "$cur_out" ]] || ! num_le "$cur_out" "$pout" || ! num_le "$pout" "$cur_out" && changed=1
    if [[ -n "$pc" ]] && { [[ -z "$cur_c" ]] || ! num_le "$cur_c" "$pc" || ! num_le "$pc" "$cur_c"; }; then changed=1; fi
    local detail="in ${cur_in:-unset} -> $pin, out ${cur_out:-unset} -> $pout"
    if [[ -n "$pc" ]]; then detail+=", cached ${cur_c:-unset} -> $pc"; else detail+=", no cached-input price published"; fi
    if (( changed )); then
      edits+=("$sec|$pin|$pout|$pc")
      if (( dry )); then info pricing "$label" "$model${ver:+ $ver} ($region, $want): $detail (dry run)"
      else pass pricing "$label" "$model${ver:+ $ver} ($region, $want): $detail"; fi
      add_row "$model${ver:+ $ver}" "$label" "$region" "$want" "$pin" "${pc:--}" "$pout" "$( (( dry )) && echo "would update" || echo updated)"
    else
      pass pricing "$label" "$model${ver:+ $ver} ($region, $want): already the official price (in $pin, out $pout${pc:+, cached $pc})"
      add_row "$model${ver:+ $ver}" "$label" "$region" "$want" "$pin" "${pc:--}" "$pout" "unchanged"
    fi
  done

  if (( ${#edits[@]} == 0 )); then
    info pricing "config" "nothing to update in $UMBRA_CONFIG_PATH"
    umbra_finish
  fi
  if (( dry )); then
    info pricing "config" "dry run - $UMBRA_CONFIG_PATH not modified (${#edits[@]} pricing block(s) would change)"
    umbra_finish
  fi
  mapfile -t L < "$UMBRA_CONFIG_PATH"
  L=("${L[@]%$'\r'}")
  local e esec ein eout ec
  for e in "${edits[@]}"; do
    IFS='|' read -r esec ein eout ec <<< "$e"
    if ! pricing_set "$esec" "$ein" "$eout" "$ec"; then
      fail pricing "config" "could not locate the $esec block in $UMBRA_CONFIG_PATH - edit it by hand"
      umbra_finish
    fi
  done
  local tmp="$UMBRA_CONFIG_PATH.umbra-edit.$$"
  printf '%s\n' "${L[@]}" > "$tmp" && mv "$tmp" "$UMBRA_CONFIG_PATH"
  # read back: every edited value must be in the file
  local bad=0
  yaml_load "$UMBRA_CONFIG_PATH" || bad=1
  if (( ! bad )); then
    for e in "${edits[@]}"; do
      IFS='|' read -r esec ein eout ec <<< "$e"
      if [[ "$esec" == candidates.* ]]; then path="candidates.$(cand_index "${esec#candidates.}")"; else path=$esec; fi
      [[ "$(cfg_get "$path.pricing.input_per_1m")" == "$ein" && "$(cfg_get "$path.pricing.output_per_1m")" == "$eout" ]] || bad=1
      [[ -z "$ec" || "$(cfg_get "$path.pricing.cached_input_per_1m")" == "$ec" ]] || bad=1
    done
  fi
  if (( bad )); then
    fail pricing "config" "$UMBRA_CONFIG_PATH was written but the new prices could not be read back - check the file"
  else
    pass pricing "config" "${#edits[@]} pricing block(s) updated in $UMBRA_CONFIG_PATH"
  fi
  umbra_finish
}

main "$@"
