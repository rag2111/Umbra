#!/usr/bin/env bash
# UMBRA operator CLI - shared Bash library, sourced by every scripts/bash/*.sh.
#
# Contents: colours, logging, result collection (PASS/WARN/FAIL/INFO), table / JSON / records rendering,
# argument helpers, Azure CLI wrappers with error capture, a YAML-subset parser, config getters, candidate
# helpers, Key Vault helpers, the model-catalog check shared by `check foundry` / `check quota`, a minimal
# JSON value extractor (jq when installed, pure Bash otherwise) and a policy XML checker.
#
# Requirements: bash 4+, Azure CLI (`az`) for Azure commands, POSIX utilities (awk, sed, grep, date, base64).
# No Python, no Node. jq is optional.

if [[ -n "${_UMBRA_COMMON_LOADED:-}" ]]; then return 0; fi
_UMBRA_COMMON_LOADED=1

if [[ -z "${BASH_VERSINFO[0]:-}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
  echo "UMBRA requires bash 4 or newer (found ${BASH_VERSION:-unknown})." >&2
  exit 2
fi

shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: keep '&' literal in ${var//x/y}

UMBRA_VERSION="1.0.0"
UMBRA_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
UMBRA_ROOT=${UMBRA_ROOT:-$(cd "$UMBRA_LIB_DIR/../../.." && pwd)}
UMBRA_STATE_DIR=${UMBRA_STATE_DIR:-$UMBRA_ROOT/.umbra}
UMBRA_REPORTS_DIR=${UMBRA_REPORTS_DIR:-$UMBRA_ROOT/reports}
UMBRA_TMP_DIR="$UMBRA_STATE_DIR/tmp"
UMBRA_DEFAULT_CONFIG="$UMBRA_ROOT/config/umbra.config.yaml"

UMBRA_OUTPUT=table
UMBRA_CONFIG_PATH=""
UMBRA_COMMAND=${UMBRA_COMMAND:-umbra}
UMBRA_PREREQ_FAILED=0
UMBRA_SHIFT=1

US=$'\x1f'   # cell separator
RS=$'\x1e'   # row separator

R_STATUS=(); R_AREA=(); R_CHECK=(); R_DETAIL=()
T_TITLE=(); T_HEADER=(); T_ROWS=()
T_FLUSHED=0
UMBRA_EXTRA_KEYS=()
declare -A UMBRA_EXTRA=()

C_PASS=""; C_WARN=""; C_FAIL=""; C_INFO=""; C_BOLD=""; C_RESET=""
E_ERR=""; E_WARN=""; E_INFO=""; E_RESET=""

# ----------------------------------------------------------------------------------------------------------
# Colours and logging
# ----------------------------------------------------------------------------------------------------------
umbra_init_colors() {
  C_PASS=""; C_WARN=""; C_FAIL=""; C_INFO=""; C_BOLD=""; C_RESET=""
  E_ERR=""; E_WARN=""; E_INFO=""; E_RESET=""
  if [[ -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
    if [[ -t 1 && "$UMBRA_OUTPUT" == "table" ]]; then
      C_PASS=$'\e[32m'; C_WARN=$'\e[33m'; C_FAIL=$'\e[31m'; C_INFO=$'\e[36m'; C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
    fi
    if [[ -t 2 ]]; then
      E_ERR=$'\e[31m'; E_WARN=$'\e[33m'; E_INFO=$'\e[2m'; E_RESET=$'\e[0m'
    fi
  fi
}

log_info()  { printf '%s%s%s\n' "$E_INFO" "$*" "$E_RESET" >&2; }
log_warn()  { printf '%swarning: %s%s\n' "$E_WARN" "$*" "$E_RESET" >&2; }
log_error() { printf '%serror: %s%s\n' "$E_ERR" "$*" "$E_RESET" >&2; }

die_usage() {
  log_error "$*"
  echo "Run with --help for usage." >&2
  exit 2
}

# ----------------------------------------------------------------------------------------------------------
# Temporary files (never /tmp: everything lives under .umbra/tmp with restrictive permissions)
# ----------------------------------------------------------------------------------------------------------
_umbra_cleanup() {
  if [[ -d "$UMBRA_TMP_DIR" ]]; then
    rm -f "$UMBRA_TMP_DIR"/*."$$".* 2>/dev/null
  fi
}
trap _umbra_cleanup EXIT

umbra_tmp_init() {
  if [[ ! -d "$UMBRA_TMP_DIR" ]]; then
    (umask 077; mkdir -p "$UMBRA_TMP_DIR")
  fi
}

# umbra_tmp_file <label>  -> UMBRA_TMP (path, mode 600, created empty)
umbra_tmp_file() {
  umbra_tmp_init
  UMBRA_TMP="$UMBRA_TMP_DIR/$1.$$.$RANDOM"
  (umask 077; : > "$UMBRA_TMP")
}

# ----------------------------------------------------------------------------------------------------------
# Text helpers
# ----------------------------------------------------------------------------------------------------------
_sanitize() {  # replace tabs / newlines / separators by spaces -> _S
  _S=$1
  _S=${_S//$'\r'/}
  _S=${_S//$'\n'/ }
  _S=${_S//$'\t'/ }
  _S=${_S//$US/ }
  _S=${_S//$RS/ }
}

_padr() {  # _padr <text> <width> -> _P (right-padded, never truncated)
  local s=$1 w=$2 n
  n=$(( w - ${#s} ))
  if (( n > 0 )); then printf -v _P '%s%*s' "$s" "$n" ''; else _P=$s; fi
}

trim() {  # trim <text> -> stdout
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

lower() { printf '%s' "${1,,}"; }

# PascalCase -> kebab etc. are not needed in Bash; flags are already kebab-case.

fmt_num() {  # 10.0 -> 10, None/null -> ""
  local v=$1
  [[ "$v" == "None" || "$v" == "null" ]] && v=""
  if [[ "$v" =~ ^-?[0-9]+\.0+$ ]]; then v=${v%%.*}; fi
  printf '%s' "$v"
}

is_number() { [[ "$1" =~ ^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$ ]]; }
is_int() { [[ "$1" =~ ^-?[0-9]+$ ]]; }

# float comparison / arithmetic through awk (POSIX)
num_le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) <= (b + 0)) }'; }
num_calc() { awk "BEGIN { printf \"%s\", $1 }"; }

mask_secret() {  # never print a secret: only its length
  printf 'masked, %s chars' "${#1}"
}

today_utc() {
  if [[ -n "${UMBRA_TODAY:-}" ]]; then printf '%s' "$UMBRA_TODAY"; else date -u +%Y-%m-%d; fi
}

date_plus_days() {  # date_plus_days <yyyy-mm-dd> <n>
  local d=$1 n=$2 out
  out=$(date -u -d "$d + $n days" +%Y-%m-%d 2>/dev/null) ||
    out=$(date -u -j -v+"${n}"d -f %Y-%m-%d "$d" +%Y-%m-%d 2>/dev/null) || out=""
  printf '%s' "$out"
}

now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local t=${EPOCHREALTIME/[.,]/}
    printf '%s' "$(( t / 1000 ))"
  else
    local t
    t=$(date +%s%N 2>/dev/null)
    if [[ "$t" =~ ^[0-9]+$ && ${#t} -gt 12 ]]; then printf '%s' "$(( t / 1000000 ))"; else printf '%s' "$(( $(date +%s) * 1000 ))"; fi
  fi
}

timestamp_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

abs_path() {  # abs_path <path> -> absolute path (file may not exist yet)
  local p=$1
  if [[ "$p" != /* ]]; then p="$PWD/$p"; fi
  local d b
  d=$(dirname "$p"); b=$(basename "$p")
  if [[ -d "$d" ]]; then printf '%s/%s' "$(cd "$d" && pwd)" "$b"; else printf '%s' "$p"; fi
}

in_list() {  # in_list <needle> <items...>
  local n=$1; shift
  local i
  for i in "$@"; do [[ "$i" == "$n" ]] && return 0; done
  return 1
}

# ----------------------------------------------------------------------------------------------------------
# JSON helpers
# ----------------------------------------------------------------------------------------------------------
json_str() {  # json_str <text> -> JSON string literal on stdout
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  s=${s//$'\b'/\\b}
  s=${s//$'\f'/\\f}
  s=${s//$'\e'/\\u001b}
  s=${s//$US/\\u001f}
  s=${s//$RS/\\u001e}
  printf '"%s"' "$s"
}

# --- minimal JSON value extractor (pure Bash fallback when jq is not installed) ----------------------------
_jp_ws() {
  while (( JP < ${#JS} )); do
    case "${JS:JP:1}" in
      ' '|$'\n'|$'\t'|$'\r') ((JP++)) ;;
      *) return 0 ;;
    esac
  done
}

_utf8() {  # _utf8 <4 hex digits> -> _U (UTF-8 bytes, locale independent)
  local cp=$((16#$1)) fmt
  if (( cp < 0x80 )); then printf -v fmt '\\x%02x' "$cp"
  elif (( cp < 0x800 )); then printf -v fmt '\\x%02x\\x%02x' $((0xC0 | cp >> 6)) $((0x80 | (cp & 0x3F)))
  else printf -v fmt '\\x%02x\\x%02x\\x%02x' $((0xE0 | cp >> 12)) $((0x80 | ((cp >> 6) & 0x3F))) $((0x80 | (cp & 0x3F))); fi
  printf -v _U "$fmt"
}

_jp_string() {  # JS[JP] == '"' -> JP_STR (unescaped), JP after closing quote
  local out="" c h
  ((JP++))
  while (( JP < ${#JS} )); do
    c=${JS:JP:1}
    if [[ "$c" == '"' ]]; then ((JP++)); JP_STR=$out; return 0; fi
    if [[ "$c" == '\' ]]; then
      c=${JS:JP+1:1}
      case "$c" in
        n) out+=$'\n' ;; t) out+=$'\t' ;; r) out+=$'\r' ;; b) out+=$'\b' ;; f) out+=$'\f' ;;
        u) h=${JS:JP+2:4}; _utf8 "$h"; out+=$_U; ((JP+=4)) ;;
        *) out+=$c ;;
      esac
      ((JP+=2))
      continue
    fi
    out+=$c
    ((JP++))
  done
  JP_STR=$out
  return 1
}

_jp_skip() {  # skip one JSON value starting at JP
  _jp_ws
  local c=${JS:JP:1} depth=0
  case "$c" in
    '"') _jp_string ;;
    '{'|'[')
      while (( JP < ${#JS} )); do
        c=${JS:JP:1}
        case "$c" in
          '"') _jp_string; continue ;;
          '{'|'[') ((depth++)) ;;
          '}'|']') ((depth--)); if (( depth == 0 )); then ((JP++)); return 0; fi ;;
        esac
        ((JP++))
      done ;;
    *)
      while (( JP < ${#JS} )); do
        case "${JS:JP:1}" in ','|'}'|']'|' '|$'\n'|$'\t'|$'\r') return 0 ;; esac
        ((JP++))
      done ;;
  esac
}

_json_get_bash() {  # _json_get_bash <json> <dotted.path>
  local LC_ALL=C
  JS=$1; JP=0
  local seg c found i start
  local -a segs=()
  [[ -n "$2" ]] && IFS=. read -r -a segs <<< "$2"
  for seg in "${segs[@]}"; do
    _jp_ws
    c=${JS:JP:1}
    if [[ "$c" == '{' ]]; then
      ((JP++)); found=0
      while (( JP < ${#JS} )); do
        _jp_ws
        [[ "${JS:JP:1}" == '}' ]] && break
        [[ "${JS:JP:1}" == '"' ]] || return 1
        _jp_string; local key=$JP_STR
        _jp_ws; [[ "${JS:JP:1}" == ':' ]] || return 1; ((JP++))
        if [[ "$key" == "$seg" ]]; then found=1; break; fi
        _jp_skip; _jp_ws
        [[ "${JS:JP:1}" == ',' ]] && ((JP++))
      done
      (( found )) || return 1
    elif [[ "$c" == '[' ]]; then
      [[ "$seg" =~ ^[0-9]+$ ]] || return 1
      ((JP++))
      for ((i = 0; i < seg; i++)); do
        _jp_ws; [[ "${JS:JP:1}" == ']' ]] && return 1
        _jp_skip; _jp_ws
        [[ "${JS:JP:1}" == ',' ]] && ((JP++))
      done
      _jp_ws; [[ "${JS:JP:1}" == ']' ]] && return 1
    else
      return 1
    fi
  done
  _jp_ws
  c=${JS:JP:1}
  case "$c" in
    '"') _jp_string; printf '%s' "$JP_STR" ;;
    '{'|'[') start=$JP; _jp_skip; printf '%s' "${JS:start:JP-start}" ;;
    *) start=$JP; _jp_skip; local v=${JS:start:JP-start}; [[ "$v" != "null" ]] && printf '%s' "$v" ;;
  esac
  return 0
}

# json_get <json> <dotted.path>   e.g. json_get "$body" choices.0.message.content
json_get() {
  if command -v jq >/dev/null 2>&1 && [[ -z "${UMBRA_NO_JQ:-}" ]]; then
    local filter="" seg
    local -a segs=()
    [[ -n "$2" ]] && IFS=. read -r -a segs <<< "$2"
    for seg in "${segs[@]}"; do
      if [[ "$seg" =~ ^[0-9]+$ ]]; then filter+="[$seg]"; else filter+="[\"$seg\"]"; fi
    done
    printf '%s' "$1" | jq -r "if type == \"object\" or type == \"array\" then (.${filter#.} // empty) else empty end | if type == \"object\" or type == \"array\" then tojson else . end" 2>/dev/null
    return 0
  fi
  _json_get_bash "$1" "$2"
}

# ----------------------------------------------------------------------------------------------------------
# Results and tables (results print immediately; tables print at the next section() or at the end)
# ----------------------------------------------------------------------------------------------------------
_status_color() {
  case "$1" in PASS) _C=$C_PASS ;; WARN) _C=$C_WARN ;; FAIL) _C=$C_FAIL ;; *) _C=$C_INFO ;; esac
}

# add_result <PASS|WARN|FAIL|INFO> <area> <check> <detail>
add_result() {
  local st=$1 area check detail
  _sanitize "$2"; area=$_S
  _sanitize "$3"; check=$_S
  _sanitize "$4"; detail=$_S
  R_STATUS+=("$st"); R_AREA+=("$area"); R_CHECK+=("$check"); R_DETAIL+=("$detail")
  case "$UMBRA_OUTPUT" in
    table)
      _status_color "$st"
      local a c
      _padr "$area" 12; a=$_P
      _padr "$check" 30; c=$_P
      printf '%s%-4s%s  %s %s %s\n' "$_C" "$st" "$C_RESET" "$a" "$c" "$detail" ;;
    records)
      printf 'R\t%s\t%s\t%s\t%s\n' "$st" "$area" "$check" "$detail" ;;
  esac
}

pass() { add_result PASS "$@"; }
warn() { add_result WARN "$@"; }
fail() { add_result FAIL "$@"; }
info() { add_result INFO "$@"; }

# add_table <title> <header cells...>
add_table() {
  local h="" c first=1
  for c in "${@:2}"; do
    _sanitize "$c"
    if (( first )); then h=$_S; first=0; else h+="$US$_S"; fi
  done
  _sanitize "$1"
  T_TITLE+=("$_S"); T_HEADER+=("$h"); T_ROWS+=("")
}

# add_row <cells...>  (appends to the last table)
add_row() {
  local n=$(( ${#T_TITLE[@]} - 1 ))
  (( n < 0 )) && return 0
  local r="" c first=1
  for c in "$@"; do
    _sanitize "$c"
    [[ -z "$_S" ]] && _S="-"
    if (( first )); then r=$_S; first=0; else r+="$US$_S"; fi
  done
  if [[ -z "${T_ROWS[n]}" ]]; then T_ROWS[n]=$r; else T_ROWS[n]+="$RS$r"; fi
}

table_row_count() {  # rows of the last table
  local n=$(( ${#T_TITLE[@]} - 1 ))
  (( n < 0 )) && { echo 0; return; }
  if [[ -z "${T_ROWS[n]}" ]]; then echo 0; return; fi
  local -a rows=()
  IFS=$RS read -r -a rows <<< "${T_ROWS[n]}"
  echo "${#rows[@]}"
}

_render_table() {
  local i=$1 j k
  local -a hdr=() rows=() cells=() w=()
  IFS=$US read -r -a hdr <<< "${T_HEADER[i]}"
  [[ -n "${T_ROWS[i]}" ]] && IFS=$RS read -r -a rows <<< "${T_ROWS[i]}"
  for ((k = 0; k < ${#hdr[@]}; k++)); do w[k]=${#hdr[k]}; done
  for j in "${rows[@]}"; do
    IFS=$US read -r -a cells <<< "$j"
    for ((k = 0; k < ${#hdr[@]}; k++)); do
      (( ${#cells[k]} > w[k] )) && w[k]=${#cells[k]}
    done
  done
  local last=$(( ${#hdr[@]} - 1 )) line sep
  printf '\n%s%s%s\n' "$C_BOLD" "${T_TITLE[i]}" "$C_RESET"
  line=""; sep=""
  for ((k = 0; k <= last; k++)); do
    if (( k < last )); then _padr "${hdr[k]}" "${w[k]}"; line+="$_P  "; else line+="${hdr[k]}"; fi
    local d; printf -v d '%*s' "${w[k]}" ''; d=${d// /-}
    if (( k < last )); then sep+="$d  "; else sep+="$d"; fi
  done
  printf '%s\n%s\n' "$line" "$sep"
  if (( ${#rows[@]} == 0 )); then
    printf '(none)\n'
  fi
  for j in "${rows[@]}"; do
    IFS=$US read -r -a cells <<< "$j"
    line=""
    for ((k = 0; k <= last; k++)); do
      if (( k < last )); then _padr "${cells[k]:-}" "${w[k]}"; line+="$_P  "; else line+="${cells[k]:-}"; fi
    done
    printf '%s\n' "$line"
  done
}

_flush_tables() {
  local i
  while (( T_FLUSHED < ${#T_TITLE[@]} )); do
    i=$T_FLUSHED
    case "$UMBRA_OUTPUT" in
      table) _render_table "$i" ;;
      records)
        printf 'T\t%s\t%s\n' "${T_TITLE[i]}" "${T_HEADER[i]}"
        if [[ -n "${T_ROWS[i]}" ]]; then
          local -a rows=()
          IFS=$RS read -r -a rows <<< "${T_ROWS[i]}"
          local r
          for r in "${rows[@]}"; do printf 'W\t%s\n' "$r"; done
        fi ;;
    esac
    T_FLUSHED=$(( i + 1 ))
  done
}

# set_extra <key> <value>  -> top-level JSON field (e.g. subscription, verdict)
set_extra() {
  [[ -z "${UMBRA_EXTRA[$1]+x}" ]] && UMBRA_EXTRA_KEYS+=("$1")
  UMBRA_EXTRA[$1]=$2
  [[ "$UMBRA_OUTPUT" == "records" ]] && printf 'X\t%s\t%s\n' "$1" "$2"
  return 0
}

section() {
  _flush_tables
  [[ "$UMBRA_OUTPUT" == "table" ]] && printf '\n%s== %s ==%s\n' "$C_BOLD" "$1" "$C_RESET"
  return 0
}

count_status() {  # count_status <STATUS>
  local n=0 s
  for s in "${R_STATUS[@]}"; do [[ "$s" == "$1" ]] && ((n++)); done
  echo "$n"
}

# render_json [exit_code] -> full JSON document on stdout
render_json() {
  local code=${1:-0} i j k first
  local np nw nf ni overall=PASS
  np=$(count_status PASS); nw=$(count_status WARN); nf=$(count_status FAIL); ni=$(count_status INFO)
  (( nw > 0 )) && overall=WARN
  (( nf > 0 )) && overall=FAIL
  printf '{\n'
  printf '  "command": %s,\n' "$(json_str "$UMBRA_COMMAND")"
  printf '  "timestamp": %s,\n' "$(json_str "${UMBRA_TIMESTAMP:-$(timestamp_iso)}")"
  printf '  "config": %s,\n' "$(json_str "$UMBRA_CONFIG_PATH")"
  for k in "${UMBRA_EXTRA_KEYS[@]}"; do
    printf '  %s: %s,\n' "$(json_str "$k")" "$(json_str "${UMBRA_EXTRA[$k]}")"
  done
  printf '  "status": %s,\n' "$(json_str "$overall")"
  printf '  "exit_code": %s,\n' "$code"
  printf '  "summary": { "pass": %s, "warn": %s, "fail": %s, "info": %s },\n' "$np" "$nw" "$nf" "$ni"
  printf '  "checks": ['
  first=1
  for ((i = 0; i < ${#R_STATUS[@]}; i++)); do
    (( first )) || printf ','
    first=0
    printf '\n    { "status": %s, "area": %s, "check": %s, "detail": %s }' \
      "$(json_str "${R_STATUS[i]}")" "$(json_str "${R_AREA[i]}")" "$(json_str "${R_CHECK[i]}")" "$(json_str "${R_DETAIL[i]}")"
  done
  (( first )) && printf ']' || printf '\n  ]'
  printf ',\n  "tables": ['
  first=1
  for ((i = 0; i < ${#T_TITLE[@]}; i++)); do
    (( first )) || printf ','
    first=0
    local -a hdr=() rows=() cells=()
    IFS=$US read -r -a hdr <<< "${T_HEADER[i]}"
    [[ -n "${T_ROWS[i]}" ]] && IFS=$RS read -r -a rows <<< "${T_ROWS[i]}"
    printf '\n    { "title": %s, "header": [' "$(json_str "${T_TITLE[i]}")"
    for ((k = 0; k < ${#hdr[@]}; k++)); do (( k > 0 )) && printf ', '; json_str "${hdr[k]}"; done
    printf '], "rows": ['
    for ((j = 0; j < ${#rows[@]}; j++)); do
      (( j > 0 )) && printf ', '
      IFS=$US read -r -a cells <<< "${rows[j]}"
      printf '['
      for ((k = 0; k < ${#hdr[@]}; k++)); do (( k > 0 )) && printf ', '; json_str "${cells[k]:-}"; done
      printf ']'
    done
    printf '] }'
  done
  (( first )) && printf ']' || printf '\n  ]'
  printf '\n}\n'
}

# umbra_exit_code -> 0 ok / 1 FAIL found / 2 prerequisites missing
umbra_exit_code() {
  if (( UMBRA_PREREQ_FAILED )); then echo 2; return; fi
  if (( $(count_status FAIL) > 0 )); then echo 1; return; fi
  echo 0
}

umbra_finish() {
  local code
  code=$(umbra_exit_code)
  _flush_tables
  case "$UMBRA_OUTPUT" in
    table)
      if (( ${#R_STATUS[@]} > 0 )); then
        printf '\n%sSummary:%s %s PASS, %s WARN, %s FAIL, %s INFO\n' "$C_BOLD" "$C_RESET" \
          "$(count_status PASS)" "$(count_status WARN)" "$(count_status FAIL)" "$(count_status INFO)"
      fi ;;
    json) render_json "$code" ;;
    records) printf 'E\t%s\n' "$code" ;;
  esac
  exit "$code"
}

# prereq_fail <check> <detail>  -> records FAIL, exits 2
prereq_fail() {
  add_result FAIL prereq "$1" "$2"
  UMBRA_PREREQ_FAILED=1
  umbra_finish
}

# ----------------------------------------------------------------------------------------------------------
# Argument helpers
# ----------------------------------------------------------------------------------------------------------
# umbra_normalize_args "$@" -> UMBRA_ARGS (splits --flag=value)
umbra_normalize_args() {
  UMBRA_ARGS=()
  local a
  for a in "$@"; do
    if [[ "$a" == --*=* ]]; then UMBRA_ARGS+=("${a%%=*}" "${a#*=}"); else UMBRA_ARGS+=("$a"); fi
  done
}

need_value() {  # need_value "$@" (inside the parse loop)
  if [[ $# -lt 2 || -z "$2" ]]; then die_usage "$1 requires a value"; fi
}

# umbra_common_flag "$@" -> 0 + UMBRA_SHIFT when $1 is a common flag, 1 otherwise. Needs usage() defined.
umbra_common_flag() {
  case "$1" in
    -c|--config) need_value "$@"; UMBRA_CONFIG_PATH=$2; UMBRA_SHIFT=2 ;;
    -o|--output)
      need_value "$@"
      case "$2" in table|json|records) UMBRA_OUTPUT=$2 ;; *) die_usage "--output must be table or json" ;; esac
      UMBRA_SHIFT=2 ;;
    --no-color) NO_COLOR=1; UMBRA_SHIFT=1 ;;
    -h|--help) usage; exit 0 ;;
    *) return 1 ;;
  esac
  return 0
}

# umbra_setup <command label>  (call after argument parsing)
umbra_setup() {
  UMBRA_COMMAND=$1
  if [[ -z "$UMBRA_CONFIG_PATH" ]]; then UMBRA_CONFIG_PATH=${UMBRA_CONFIG:-$UMBRA_DEFAULT_CONFIG}; fi
  UMBRA_CONFIG_PATH=$(abs_path "$UMBRA_CONFIG_PATH")
  UMBRA_TIMESTAMP=$(timestamp_iso)
  umbra_init_colors
}

# ----------------------------------------------------------------------------------------------------------
# Azure CLI wrappers
# ----------------------------------------------------------------------------------------------------------
# az_run <args...> -> AZ_OUT, AZ_ERR, AZ_RC (stderr captured, never mixed with stdout)
az_run() {
  AZ_OUT=""; AZ_ERR=""; AZ_RC=0
  umbra_tmp_file az-err
  local ef=$UMBRA_TMP
  AZ_OUT=$(az "$@" --only-show-errors 2>"$ef")
  AZ_RC=$?
  AZ_ERR=$(<"$ef")
  rm -f "$ef"
  AZ_OUT=${AZ_OUT//$'\r'/}
  return "$AZ_RC"
}

# az_lines -> AZ_LINES (one element per output line, "None" normalised to "")
az_lines() {
  AZ_LINES=()
  [[ -z "$AZ_OUT" ]] && return 0
  local l
  while IFS= read -r l || [[ -n "$l" ]]; do
    [[ "$l" == "None" ]] && l=""
    AZ_LINES+=("$l")
  done <<< "$AZ_OUT"
}

# split_tsv <line> -> F (fields; empty fields preserved, "None" -> "")
split_tsv() {
  local line=${1//$'\t'/$US} i
  F=()
  IFS=$US read -r -a F <<< "$line"
  for i in "${!F[@]}"; do [[ "${F[i]}" == "None" || "${F[i]}" == "null" ]] && F[i]=""; done
  return 0
}

az_err_summary() {  # first meaningful error line of AZ_ERR (max 220 chars)
  local l out=""
  while IFS= read -r l; do
    l=$(trim "$l")
    [[ -z "$l" ]] && continue
    out=${l#ERROR: }
    break
  done <<< "$AZ_ERR"
  [[ -z "$out" ]] && out="az exited with code $AZ_RC"
  (( ${#out} > 220 )) && out="${out:0:217}..."
  printf '%s' "$out"
}

az_not_found() {
  [[ "$AZ_ERR" =~ (ResourceNotFound|ResourceGroupNotFound|NotFound|was\ not\ found|could\ not\ be\ found|does\ not\ exist) ]]
}

az_http_status() {  # best-effort HTTP status from an az rest error
  local e=$AZ_ERR
  if [[ "$e" =~ (Unauthorized|401) ]]; then echo 401
  elif [[ "$e" =~ (Forbidden|403) ]]; then echo 403
  elif [[ "$e" =~ (Not\ Found|NotFound|404) ]]; then echo 404
  elif [[ "$e" =~ (Too\ Many\ Requests|429) ]]; then echo 429
  elif [[ "$e" =~ (Bad\ Request|400) ]]; then echo 400
  elif [[ "$e" =~ ([5][0-9][0-9]) ]]; then echo "${BASH_REMATCH[1]}"
  else echo 0; fi
}

require_az_cli() {
  command -v az >/dev/null 2>&1 ||
    prereq_fail "azure-cli" "Azure CLI (az) not found on PATH - install it: https://aka.ms/installazurecli"
}

# az_try_login -> 0 when signed in (sets AZ_SUB_ID ...), 1 otherwise (no exit)
az_try_login() {
  AZ_LOGGED_IN=0
  az_run account show --query "[id, name, tenantId, user.name, user.type, state]" -o tsv || return 1
  az_lines
  AZ_SUB_ID=${AZ_LINES[0]:-}; AZ_SUB_NAME=${AZ_LINES[1]:-}; AZ_TENANT=${AZ_LINES[2]:-}
  AZ_USER=${AZ_LINES[3]:-}; AZ_USER_TYPE=${AZ_LINES[4]:-}; AZ_SUB_STATE=${AZ_LINES[5]:-}
  AZ_LOGGED_IN=1
}

# require_az -> exits 2 when az is missing or not signed in. Sets AZ_SUB_ID, AZ_SUB_NAME, AZ_TENANT, AZ_USER,
# AZ_USER_TYPE, AZ_SUB_STATE.
require_az() {
  if ! command -v az >/dev/null 2>&1; then
    prereq_fail "azure-cli" "Azure CLI (az) not found on PATH - install it: https://aka.ms/installazurecli"
  fi
  if ! az_run account show --query "[id, name, tenantId, user.name, user.type, state]" -o tsv; then
    prereq_fail "az-login" "not signed in to the Azure CLI - run: az login ($(az_err_summary))"
  fi
  az_lines
  AZ_SUB_ID=${AZ_LINES[0]:-}; AZ_SUB_NAME=${AZ_LINES[1]:-}; AZ_TENANT=${AZ_LINES[2]:-}
  AZ_USER=${AZ_LINES[3]:-}; AZ_USER_TYPE=${AZ_LINES[4]:-}; AZ_SUB_STATE=${AZ_LINES[5]:-}
  local want=""
  if (( ${#CFG[@]} > 0 )); then want=$(cfg_get umbra.subscription_id); fi
  if [[ -n "$want" && "$want" != "$AZ_SUB_ID" ]]; then
    prereq_fail "subscription" "active subscription $AZ_SUB_ID differs from umbra.subscription_id $want - run: az account set --subscription $want"
  fi
  return 0
}

# ----------------------------------------------------------------------------------------------------------
# YAML subset parser
#   block maps, block lists ("- key: v" / "- v"), flow maps {a: 1}, flow lists [a, b], quoted strings,
#   comments. Flattens to CFG["candidates.0.id"]="fw-llama", CFG["production.pricing.input_per_1m"]="2.50".
#   CFG_Q[key]=1 for quoted scalars, CFG_KIND[path]=map|list|scalar|null, CFG_LEN[list]=n,
#   CFG_CHILDREN[map]="k1<US>k2<US>" (ordered), CFG_KEYS=(scalar keys in document order).
# ----------------------------------------------------------------------------------------------------------
declare -A CFG=() CFG_Q=() CFG_KIND=() CFG_LEN=() CFG_CHILDREN=()
CFG_KEYS=()
YAML_ERRORS=()

_yaml_join() { if [[ -z "$1" ]]; then _J=$2; else _J="$1.$2"; fi; }

_yaml_add_child() {  # parent key
  local p=${1:-@} k=$2
  [[ "$p" != "@" && ( -z "${CFG_KIND[$p]:-}" || "${CFG_KIND[$p]}" == "null" ) ]] && CFG_KIND[$p]=map
  case "$US${CFG_CHILDREN[$p]:-}" in *"$US$k$US"*) return 0 ;; esac
  CFG_CHILDREN[$p]+="$k$US"
}

_yaml_strip_comment() {
  local s=$1 i c q="" prev=" " n
  if [[ "$s" != *'#'* ]]; then _YS=$s; return; fi
  n=${#s}
  for ((i = 0; i < n; i++)); do
    c=${s:i:1}
    if [[ -n "$q" ]]; then
      if [[ "$q" == '"' && "$c" == '\' ]]; then ((i++)); prev=x; continue; fi
      [[ "$c" == "$q" ]] && q=""
    elif [[ ( "$c" == '"' || "$c" == "'" ) && "$prev" =~ [[:space:]:\[\{,-] ]]; then
      q=$c
    elif [[ "$c" == '#' && "$prev" =~ [[:space:]] ]]; then
      _YS=${s:0:i}; return
    fi
    prev=$c
  done
  _YS=$s
}

_yaml_unquote() {  # -> _UV, _UQ (1 when quoted)
  local v=$1
  _UQ=0
  if [[ ${#v} -ge 2 && "${v:0:1}" == '"' && "${v: -1}" == '"' ]]; then
    v=${v:1:${#v}-2}
    local out="" i c n=${#v}
    for ((i = 0; i < n; i++)); do
      c=${v:i:1}
      if [[ "$c" == '\' && $((i + 1)) -lt $n ]]; then
        ((i++)); c=${v:i:1}
        case "$c" in n) out+=$'\n' ;; t) out+=$'\t' ;; r) out+=$'\r' ;; *) out+=$c ;; esac
      else
        out+=$c
      fi
    done
    _UV=$out; _UQ=1
  elif [[ ${#v} -ge 2 && "${v:0:1}" == "'" && "${v: -1}" == "'" ]]; then
    v=${v:1:${#v}-2}
    _UV=${v//\'\'/\'}; _UQ=1
  else
    _UV=$v
  fi
}

_yaml_set_scalar() {  # path raw
  _yaml_unquote "$2"
  [[ -z "${CFG[$1]+x}" ]] && CFG_KEYS+=("$1")
  CFG[$1]=$_UV; CFG_Q[$1]=$_UQ; CFG_KIND[$1]=scalar
}

_yaml_split_kv() {  # -> Y_KEY, Y_VAL ; returns 1 when the text is not "key: value"
  local s=$1 k rest q
  case "$s" in
    \"*|\'*)
      q=${s:0:1}; rest=${s:1}
      [[ "$rest" == *"$q"* ]] || return 1
      k=${rest%%"$q"*}; rest=${rest#*"$q"}
      [[ "$rest" == :* ]] || return 1
      rest=${rest:1}
      [[ -z "$rest" || "$rest" == " "* ]] || return 1 ;;
    \{*|\[*) return 1 ;;
    *)
      if [[ "$s" == *': '* ]]; then k=${s%%': '*}; rest=${s#*': '}
      elif [[ "$s" == *: ]]; then k=${s%:}; rest=""
      else return 1; fi ;;
  esac
  Y_KEY=$(trim "$k"); Y_VAL=$(trim "$rest")
  [[ -n "$Y_KEY" ]]
}

# --- flow collections ---------------------------------------------------------------------------------------
_yf_ws() { while (( FP < ${#FS} )) && [[ "${FS:FP:1}" == [[:space:]] ]]; do ((FP++)); done; }

_yf_scalar() {  # $1 = stop chars -> _FV raw scalar text (quotes kept)
  local stop=$1 start c q
  _yf_ws
  start=$FP
  c=${FS:FP:1}
  if [[ "$c" == '"' || "$c" == "'" ]]; then
    q=$c; ((FP++))
    while (( FP < ${#FS} )); do
      c=${FS:FP:1}
      if [[ "$q" == '"' && "$c" == '\' ]]; then ((FP += 2)); continue; fi
      if [[ "$c" == "$q" ]]; then
        if [[ "$q" == "'" && "${FS:FP+1:1}" == "'" ]]; then ((FP += 2)); continue; fi
        ((FP++)); break
      fi
      ((FP++))
    done
    _FV=${FS:start:FP-start}
    return 0
  fi
  while (( FP < ${#FS} )); do
    c=${FS:FP:1}
    [[ "$stop" == *"$c"* ]] && break
    ((FP++))
  done
  _FV=$(trim "${FS:start:FP-start}")
}

_yf_value() {  # path
  local path=$1 c idx key
  _yf_ws
  c=${FS:FP:1}
  if [[ "$c" == '{' ]]; then
    ((FP++)); CFG_KIND[$path]=map
    while (( FP < ${#FS} )); do
      _yf_ws
      if [[ "${FS:FP:1}" == '}' ]]; then ((FP++)); return 0; fi
      _yf_scalar ':,}'
      _yaml_unquote "$_FV"; key=$_UV
      _yf_ws
      if [[ "${FS:FP:1}" != ':' ]]; then YAML_ERRORS+=("flow map: expected ':' after '$key'"); return 1; fi
      ((FP++))
      _yaml_add_child "$path" "$key"
      _yaml_join "$path" "$key"
      _yf_value "$_J" || return 1
      _yf_ws
      c=${FS:FP:1}; ((FP++))
      [[ "$c" == ',' ]] && continue
      [[ "$c" == '}' ]] && return 0
      YAML_ERRORS+=("flow map: expected ',' or '}'"); return 1
    done
    YAML_ERRORS+=("flow map: missing '}'"); return 1
  elif [[ "$c" == '[' ]]; then
    ((FP++)); CFG_KIND[$path]=list; CFG_LEN[$path]=${CFG_LEN[$path]:-0}
    while (( FP < ${#FS} )); do
      _yf_ws
      if [[ "${FS:FP:1}" == ']' ]]; then ((FP++)); return 0; fi
      idx=${CFG_LEN[$path]}; CFG_LEN[$path]=$((idx + 1))
      _yf_value "$path.$idx" || return 1
      _yf_ws
      c=${FS:FP:1}; ((FP++))
      [[ "$c" == ',' ]] && continue
      [[ "$c" == ']' ]] && return 0
      YAML_ERRORS+=("flow list: expected ',' or ']'"); return 1
    done
    YAML_ERRORS+=("flow list: missing ']'"); return 1
  else
    _yf_scalar ',]}'
    _yaml_set_scalar "$path" "$_FV"
  fi
}

_yaml_value() {  # path value -> scalar or flow
  local p=$1 v=$2
  if [[ "$v" == '{'* || "$v" == '['* ]]; then
    FS=$v; FP=0
    _yf_value "$p" || YAML_ERRORS+=("line $Y_LINENO: invalid flow collection for '$p'")
  else
    _yaml_set_scalar "$p" "$v"
  fi
}

_yaml_pop() {  # pop frames the indent does not belong to
  local ind=$1
  while (( Y_N > 1 )) && (( ind < Y_MIN[Y_N - 1] )); do
    ((Y_N--))
    unset "Y_MIN[$Y_N]" "Y_PATH[$Y_N]"
  done
}

_yaml_push() { Y_MIN[Y_N]=$1; Y_PATH[Y_N]=$2; ((Y_N++)); }

_yaml_kv() {  # indent parent key value
  local ind=$1 parent=$2 key=$3 val=$4 p
  _yaml_add_child "$parent" "$key"
  _yaml_join "$parent" "$key"; p=$_J
  if [[ -z "$val" ]]; then
    [[ -z "${CFG_KIND[$p]:-}" ]] && CFG_KIND[$p]=null
    _yaml_push "$((ind + 1))" "$p"
  else
    _yaml_value "$p" "$val"
  fi
}

# yaml_load <file> -> fills CFG*; returns 1 when YAML_ERRORS is not empty
yaml_load() {
  local file=$1 raw line content indent rest rest2 col idx path ip
  CFG=(); CFG_Q=(); CFG_KIND=(); CFG_LEN=(); CFG_CHILDREN=(); CFG_KEYS=(); YAML_ERRORS=()
  Y_MIN=(0); Y_PATH=(""); Y_N=1; Y_LINENO=0
  CFG_KIND[@]=map
  while IFS= read -r raw || [[ -n "$raw" ]]; do
    ((Y_LINENO++))
    raw=${raw%$'\r'}
    if [[ "$raw" == *$'\t'* && "${raw%%[![:space:]]*}" == *$'\t'* ]]; then
      YAML_ERRORS+=("line $Y_LINENO: tab characters are not allowed in indentation"); continue
    fi
    _yaml_strip_comment "$raw"; line=$_YS
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line//[[:space:]]/}" ]] && continue
    [[ "$line" == "---" || "$line" == "..." ]] && continue
    content="${line#"${line%%[! ]*}"}"
    indent=$(( ${#line} - ${#content} ))
    if [[ "$content" == "-" || "$content" == "- "* ]]; then
      _yaml_pop "$((indent + 1))"
      path=${Y_PATH[Y_N - 1]}
      if [[ -z "$path" ]]; then
        YAML_ERRORS+=("line $Y_LINENO: the document root must be a mapping"); continue
      fi
      if [[ "${CFG_KIND[$path]:-}" == "map" && -n "${CFG_CHILDREN[$path]:-}" ]]; then
        YAML_ERRORS+=("line $Y_LINENO: list item where a mapping key was expected"); continue
      fi
      CFG_KIND[$path]=list
      idx=${CFG_LEN[$path]:-0}; CFG_LEN[$path]=$((idx + 1))
      ip="$path.$idx"
      rest=${content#-}
      rest2="${rest#"${rest%%[! ]*}"}"
      col=$(( indent + 1 + ${#rest} - ${#rest2} ))
      if [[ -z "$rest2" ]]; then
        CFG_KIND[$ip]=null
        _yaml_push "$((indent + 1))" "$ip"
      elif _yaml_split_kv "$rest2"; then
        CFG_KIND[$ip]=map
        _yaml_push "$col" "$ip"
        _yaml_kv "$col" "$ip" "$Y_KEY" "$Y_VAL"
      else
        _yaml_value "$ip" "$rest2"
      fi
    else
      _yaml_pop "$indent"
      path=${Y_PATH[Y_N - 1]}
      if [[ "${CFG_KIND[${path:-@}]:-}" == "list" ]]; then
        YAML_ERRORS+=("line $Y_LINENO: mapping key inside a list without '- '"); continue
      fi
      if ! _yaml_split_kv "$content"; then
        YAML_ERRORS+=("line $Y_LINENO: expected 'key: value' (got '$content')"); continue
      fi
      _yaml_kv "$indent" "$path" "$Y_KEY" "$Y_VAL"
    fi
  done < "$file"
  (( ${#YAML_ERRORS[@]} == 0 ))
}

# config getters ------------------------------------------------------------------------------------------
cfg_get() {  # cfg_get <key> [default]
  local k=$1 v
  if [[ -n "${CFG[$k]+x}" ]]; then
    v=${CFG[$k]}
    if [[ "${CFG_Q[$k]:-0}" != 1 && ( "$v" == "null" || "$v" == "~" ) ]]; then v=""; fi
    if [[ -n "$v" ]]; then printf '%s' "$v"; return 0; fi
  fi
  printf '%s' "${2:-}"
}

cfg_has() { [[ -n "$1" && ( -n "${CFG[$1]+x}" || -n "${CFG_KIND[$1]+x}" ) ]]; }
cfg_kind() { printf "%s" "${CFG_KIND[${1:-@}]:-}"; }
cfg_len() { printf '%s' "${CFG_LEN[$1]:-0}"; }

cfg_bool() {  # cfg_bool <key> <default true|false> -> true|false
  local v
  v=$(cfg_get "$1" "$2")
  case "${v,,}" in true|yes|on|1) echo true ;; *) echo false ;; esac
}

cfg_children() {  # cfg_children <map path> ("" = document root) -> one child key per line
  local c=${CFG_CHILDREN[${1:-@}]:-} k
  local -a arr=()
  [[ -z "$c" ]] && return 0
  IFS=$US read -r -a arr <<< "$c"
  for k in "${arr[@]}"; do [[ -n "$k" ]] && printf '%s\n' "$k"; done
}

cfg_list() {  # cfg_list <list path> -> scalar items, one per line
  local n i
  n=$(cfg_len "$1")
  for ((i = 0; i < n; i++)); do printf '%s\n' "$(cfg_get "$1.$i")"; done
}

# cfg_to_json <path> -> compact JSON of a subtree (identical algorithm in Common.psm1)
cfg_to_json() {
  local p=$1 kind=${CFG_KIND[$1]:-} out first k n i v
  case "$kind" in
    map)
      out="{"; first=1
      while IFS= read -r k; do
        (( first )) || out+=","
        first=0
        out+="$(json_str "$k"):$(cfg_to_json "$p.$k")"
      done < <(cfg_children "$p")
      printf '%s}' "$out" ;;
    list)
      out="["; n=$(cfg_len "$p")
      for ((i = 0; i < n; i++)); do (( i > 0 )) && out+=","; out+=$(cfg_to_json "$p.$i"); done
      printf '%s]' "$out" ;;
    scalar)
      v=${CFG[$p]}
      if [[ "${CFG_Q[$p]:-0}" == 1 ]]; then json_str "$v"
      elif [[ "$v" =~ ^(true|false|null)$ ]] || is_number "$v"; then printf '%s' "$v"
      elif [[ "$v" == "~" ]]; then printf 'null'
      else json_str "$v"; fi ;;
    *) printf 'null' ;;
  esac
}

# cfg_load -> loads UMBRA_CONFIG_PATH; exits 2 when missing / unparsable
cfg_load() {
  if [[ ! -f "$UMBRA_CONFIG_PATH" ]]; then
    prereq_fail "config" "configuration file not found: $UMBRA_CONFIG_PATH (copy config/umbra.config.example.yaml)"
  fi
  if ! yaml_load "$UMBRA_CONFIG_PATH"; then
    local e
    for e in "${YAML_ERRORS[@]}"; do add_result FAIL config "yaml" "$e"; done
    prereq_fail "config" "could not parse $UMBRA_CONFIG_PATH (YAML subset: block maps/lists, flow {..} [..], quoted strings, comments)"
  fi
}

# ----------------------------------------------------------------------------------------------------------
# Candidate helpers
# ----------------------------------------------------------------------------------------------------------
cand_count() { cfg_len candidates; }
cand_get() { cfg_get "candidates.$1.$2" "${3:-}"; }

cand_index() {  # cand_index <id> -> index or empty
  local n i
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    if [[ "$(cand_get "$i" id)" == "$1" ]]; then echo "$i"; return 0; fi
  done
  return 1
}

cand_enabled() { [[ "$(cfg_bool "candidates.$1.enabled" true)" == true ]]; }

# Candidate types: foundry | fireworks-foundry | baseten-foundry (Foundry deployments UMBRA can create),
# custom-foundry (existing Foundry deployment, or managed compute endpoint with base_url) and external.
CANDIDATE_TYPES=(foundry fireworks-foundry baseten-foundry custom-foundry external)
FOUNDRY_PROVISIONED_TYPES=(foundry fireworks-foundry baseten-foundry)

cand_is_provisioned() { in_list "$(cand_get "$1" type)" "${FOUNDRY_PROVISIONED_TYPES[@]}"; }

cand_is_foundry() {  # called through a Foundry account (deployment name as model)
  cand_is_provisioned "$1" || [[ "$(cand_get "$1" type)" == "custom-foundry" && -z "$(cand_get "$1" base_url)" ]]
}

cand_account() { cand_get "$1" foundry_account_name "$(cfg_get production.foundry_account_name)"; }
cand_rg() { cand_get "$1" foundry_resource_group "$(cfg_get production.foundry_resource_group)"; }
cand_project() { cand_get "$1" project_name "$(cfg_get production.project_name)"; }
cand_location() { cand_get "$1" location "$(production_location)"; }
production_location() { cfg_get production.location "$(cfg_get umbra.location)"; }

cand_create() {  # create: true (default) lets deploy create missing Foundry resources (provisioned types only)
  cand_is_provisioned "$1" && [[ "$(cfg_bool "candidates.$1.create" true)" == true ]]
}

cand_format() {  # catalog model format (model_format, else per type)
  local f
  f=$(cand_get "$1" model_format)
  if [[ -z "$f" ]]; then
    case "$(cand_get "$1" type)" in
      fireworks-foundry) f=Fireworks ;;
      baseten-foundry) f=Baseten ;;
      *) f=OpenAI ;;
    esac
  fi
  printf '%s' "$f"
}

cand_provider() {  # provider family: fireworks | baseten | external | foundry
  local t u
  t=$(cand_get "$1" type); u=$(lower "$(cand_get "$1" base_url)")
  case "$t" in
    fireworks-foundry) printf 'fireworks' ;;
    baseten-foundry) printf 'baseten' ;;
    external)
      if [[ "$u" == *fireworks.ai* ]]; then printf 'fireworks'
      elif [[ "$u" == *baseten.co* ]]; then printf 'baseten'
      else printf 'external'; fi ;;
    *) printf 'foundry' ;;
  esac
}

cand_secret() {  # Key Vault secret name holding the candidate's API key (empty = keyless / no auth); same rules as Terraform
  local i=$1 s auth
  auth=$(cand_get "$i" auth)
  if cand_is_foundry "$i"; then
    [[ "$auth" == "key" ]] && cand_get "$i" api_key_secret "$(cand_get "$i" id)-api-key"
    return 0
  fi
  [[ "$auth" == "none" ]] && return 0
  if [[ "$(cfg_kind "candidates.$i.auth")" == "map" ]]; then
    [[ "$(lower "$(cand_get "$i" auth.header)")" == "none" ]] && return 0
    s=$(cand_get "$i" auth.secret)
  fi
  [[ -z "$s" ]] && s=$(cand_get "$i" api_key_secret)
  [[ -z "$s" ]] && s="$(cand_get "$i" id)-api-key"
  printf '%s' "$s"
}

cand_auth_header() {
  local i=$1
  if [[ "$(cfg_kind "candidates.$i.auth")" == "map" ]]; then cand_get "$i" auth.header Authorization; else printf 'Authorization'; fi
}

cand_auth_prefix() {
  local i=$1
  if [[ "$(cfg_kind "candidates.$i.auth")" == "map" ]]; then
    if [[ -n "${CFG[candidates.$i.auth.prefix]+x}" ]]; then printf '%s' "${CFG[candidates.$i.auth.prefix]}"; return; fi
  fi
  printf 'Bearer '
}

cand_model() {  # model / deployment label
  local i=$1
  if cand_is_foundry "$i"; then cand_get "$i" deployment_name "$(cand_get "$i" model)"; else cand_get "$i" model; fi
}

provider_default_base_url() {
  case "$1" in
    fireworks) printf 'https://api.fireworks.ai/inference/v1' ;;
    baseten) printf 'https://inference.baseten.co/v1' ;;
    *) printf '' ;;
  esac
}

provider_key_env() {  # env var that may hold the provider key
  case "$1" in
    fireworks) printf 'FIREWORKS_API_KEY' ;;
    baseten) printf 'BASETEN_API_KEY' ;;
    external) printf 'EXTERNAL_API_KEY' ;;
  esac
}

provider_label() { case "$1" in fireworks) printf 'Fireworks' ;; baseten) printf 'Baseten' ;; *) printf '%s' "$1" ;; esac; }
provider_feature() { printf '%s.EnableDeploy' "$(provider_label "$1")"; }  # subscription feature for <provider>-foundry

pricing_label() {  # pricing_label <config path of the model block>
  local p=$1 ph in out cur
  cur=$(cfg_get "$p.pricing.currency" "$(cfg_get production.pricing.currency USD)")
  ph=$(cfg_get "$p.pricing.per_hour")
  if [[ -n "$ph" ]]; then printf '%s %s/hour' "$ph" "$cur"; return; fi
  in=$(cfg_get "$p.pricing.input_per_1m"); out=$(cfg_get "$p.pricing.output_per_1m")
  if [[ -z "$in" && -z "$out" ]]; then printf 'unpriced'; return; fi
  printf 'in %s / out %s %s per 1M' "${in:-0}" "${out:-0}" "$cur"
}

# ----------------------------------------------------------------------------------------------------------
# Terraform outputs (.umbra/outputs.json written by `umbra deploy` / `umbra env`)
# ----------------------------------------------------------------------------------------------------------
tf_output() {  # tf_output <name...> -> first non-empty output value
  local f="$UMBRA_STATE_DIR/outputs.json" n v body
  [[ -f "$f" ]] || return 1
  body=$(<"$f")
  for n in "$@"; do
    v=$(json_get "$body" "$n.value")
    if [[ -n "$v" ]]; then printf '%s' "$v"; return 0; fi
  done
  return 1
}

# ----------------------------------------------------------------------------------------------------------
# Key Vault helpers
# ----------------------------------------------------------------------------------------------------------
# vault_resolve [explicit] -> UMBRA_VAULT, UMBRA_VAULT_SOURCE (empty when not found)
vault_resolve() {
  UMBRA_VAULT=""; UMBRA_VAULT_SOURCE=""
  if [[ -n "${1:-}" ]]; then UMBRA_VAULT=$1; UMBRA_VAULT_SOURCE="--vault"; return 0; fi
  if [[ -n "${UMBRA_KEYVAULT_NAME:-}" ]]; then UMBRA_VAULT=$UMBRA_KEYVAULT_NAME; UMBRA_VAULT_SOURCE="UMBRA_KEYVAULT_NAME"; return 0; fi
  local v
  if v=$(tf_output key_vault_name keyvault_name kv_name); then UMBRA_VAULT=$v; UMBRA_VAULT_SOURCE=".umbra/outputs.json"; return 0; fi
  if az_run keyvault list --query "[?tags.umbra != null || tags.project == 'umbra'].name" -o tsv; then
    az_lines
    if (( ${#AZ_LINES[@]} > 0 )) && [[ -n "${AZ_LINES[0]}" ]]; then
      UMBRA_VAULT=${AZ_LINES[0]}; UMBRA_VAULT_SOURCE="tag umbra"
      return 0
    fi
  fi
  return 1
}

# kv_secret_get <vault> <name> -> UMBRA_SECRET (never printed). 0 ok, 1 not found, 2 other error
kv_secret_get() {
  UMBRA_SECRET=""
  if az_run keyvault secret show --vault-name "$1" --name "$2" --query value -o tsv; then
    UMBRA_SECRET=${AZ_OUT%$'\n'}
    return 0
  fi
  if [[ "$AZ_ERR" =~ (SecretNotFound|NotFound|not\ found) ]]; then return 1; fi
  return 2
}

is_placeholder_secret() { [[ -z "$1" || "$1" == "REPLACE_ME" || "$1" == "<"*">" || "$1" == "changeme" ]]; }

# headers_file <header name> <header value> -> HDR_FILE (JSON, mode 600, removed on exit)
headers_file() {
  umbra_tmp_file headers
  HDR_FILE=$UMBRA_TMP
  if [[ -n "${1:-}" && "${1,,}" != "none" ]]; then
    printf '{%s: %s, "Content-Type": "application/json"}' "$(json_str "$1")" "$(json_str "$2")" > "$HDR_FILE"
  else
    printf '{"Content-Type": "application/json"}' > "$HDR_FILE"
  fi
}

# rest_external <method> <url> <header> <value> [az args...] -> az rest --skip-authorization-header
rest_external() {
  local method=$1 url=$2 hn=$3 hv=$4
  shift 4
  headers_file "$hn" "$hv"
  az_run rest --skip-authorization-header --method "$method" --url "$url" --headers "@$HDR_FILE" "$@"
  local rc=$?
  rm -f "$HDR_FILE"
  return "$rc"
}

# ----------------------------------------------------------------------------------------------------------
# Region helpers
# ----------------------------------------------------------------------------------------------------------
EU_REGIONS=(northeurope westeurope swedencentral swedensouth francecentral francesouth germanywestcentral germanynorth
  italynorth polandcentral spaincentral norwayeast norwaywest switzerlandnorth switzerlandwest belgiumcentral
  austriaeast denmarkeast)
US_REGIONS=(eastus eastus2 westus westus2 westus3 centralus northcentralus southcentralus westcentralus)

region_is_eu() { in_list "${1,,}" "${EU_REGIONS[@]}"; }
region_is_us() { in_list "${1,,}" "${US_REGIONS[@]}"; }

declare -A _ACCOUNT_LOC=()
account_location() {  # account_location <name> <rg> -> region (cached) or empty
  local key="$1|$2"
  if [[ -z "${_ACCOUNT_LOC[$key]+x}" ]]; then
    if az_run cognitiveservices account show -n "$1" -g "$2" --query location -o tsv; then
      _ACCOUNT_LOC[$key]=${AZ_OUT%$'\n'}
    else
      _ACCOUNT_LOC[$key]=""
    fi
  fi
  printf '%s' "${_ACCOUNT_LOC[$key]}"
}

# ----------------------------------------------------------------------------------------------------------
# Model catalog (az cognitiveservices model list) - shared by check foundry / check quota / provider models
# Row fields: 0 format, 1 name, 2 version, 3 lifecycle, 4 isDefault, 5 deprecation, 6 skus, 7 cap default,
#             8 cap max, 9 sku deprecation, 10 usage names   (list fields joined with ',')
# ----------------------------------------------------------------------------------------------------------
CATALOG_QUERY="[].[model.format, model.name, model.version, model.lifecycleStatus, to_string(model.isDefaultVersion), to_string(model.deprecation.inference), join(',', not_null(model.skus[].name, \`[]\`)), join(',', not_null(model.skus[].to_string(capacity.default), \`[]\`)), join(',', not_null(model.skus[].to_string(capacity.maximum), \`[]\`)), join(',', not_null(model.skus[].to_string(deprecationDate), \`[]\`)), join(',', not_null(model.skus[].to_string(usageName), \`[]\`))]"
declare -A _CATALOG=() _CATALOG_ERR=()

catalog_load() {  # catalog_load <region> -> CATALOG_ROWS ; returns 1 (CATALOG_ERROR) on failure
  local r=${1,,}
  CATALOG_ROWS=(); CATALOG_ERROR=""
  if [[ -z "${_CATALOG[$r]+x}" ]]; then
    if az_run cognitiveservices model list -l "$r" --query "$CATALOG_QUERY" -o tsv; then
      _CATALOG[$r]=$AZ_OUT; _CATALOG_ERR[$r]=""
    else
      _CATALOG[$r]=""; _CATALOG_ERR[$r]=$(az_err_summary)
    fi
  fi
  CATALOG_ERROR=${_CATALOG_ERR[$r]}
  [[ -n "$CATALOG_ERROR" ]] && return 1
  local l
  while IFS= read -r l; do [[ -n "$l" ]] && CATALOG_ROWS+=("$l"); done <<< "${_CATALOG[$r]}"
  return 0
}

_list_at() {  # _list_at <comma list> <index>
  local -a a=()
  IFS=, read -r -a a <<< "$1"
  local v=${a[$2]:-}
  [[ "$v" == "null" || "$v" == "None" ]] && v=""
  printf '%s' "$v"
}

_list_index() {  # _list_index <comma list> <value> -> index or 1
  local -a a=()
  IFS=, read -r -a a <<< "$1"
  local i
  for i in "${!a[@]}"; do [[ "${a[i],,}" == "${2,,}" ]] && { echo "$i"; return 0; }; done
  return 1
}

catalog_check() {
  local area=$1 label=$2 region=${3,,} model=$4 format=$5 version=$6 sku=${7:-GlobalStandard} cap=$8
  CAT_QUIET=${9:-}
  CAT_POOL=""; CAT_CAPACITY=$cap; CAT_VERSION=""
  if ! catalog_load "$region"; then
    _cat_r WARN "$area" "$label catalog" "could not list the model catalog in $region: $CATALOG_ERROR"
    return 1
  fi
  local row best="" bestv="" versions=""
  local -a cand_rows=()
  for row in "${CATALOG_ROWS[@]}"; do
    split_tsv "$row"
    [[ "${F[1],,}" == "${model,,}" ]] || continue
    [[ -n "$format" && "${F[0],,}" != "${format,,}" ]] && continue
    cand_rows+=("$row")
    versions+="${versions:+, }${F[2]}"
  done
  if (( ${#cand_rows[@]} == 0 )); then
    _cat_r FAIL "$area" "$label model" "model '$model'${format:+ (format $format)} is not in the $region catalog (az cognitiveservices model list -l $region)"
    return 1
  fi
  for row in "${cand_rows[@]}"; do
    split_tsv "$row"
    if [[ -n "$version" ]]; then
      if [[ "${F[2]}" == "$version" ]]; then best=$row; break; fi
    else
      if [[ "${F[4],,}" == "true" ]]; then best=$row; break; fi
      if [[ -z "$bestv" || "${F[2]}" > "$bestv" ]]; then bestv=${F[2]}; best=$row; fi
    fi
  done
  if [[ -z "$best" ]]; then
    _cat_r FAIL "$area" "$label version" "version $version of '$model' is not available in $region (available: $versions)"
    return 1
  fi
  split_tsv "$best"
  local fmt=${F[0]} ver=${F[2]} life=${F[3]} mdep=${F[5]} skus=${F[6]} defs=${F[7]} maxs=${F[8]} sdeps=${F[9]} pools=${F[10]}
  CAT_VERSION=$ver
  local si blocking=0
  if ! si=$(_list_index "$skus" "$sku"); then
    _cat_r FAIL "$area" "$label sku" "SKU $sku is not offered for $model $ver in $region (offered: ${skus:-none})"
    return 1
  fi
  local def max sdep dep today soon
  def=$(fmt_num "$(_list_at "$defs" "$si")"); max=$(fmt_num "$(_list_at "$maxs" "$si")")
  sdep=$(_list_at "$sdeps" "$si"); [[ "$mdep" == "null" ]] && mdep=""
  [[ -z "$cap" ]] && cap=$def
  CAT_CAPACITY=$cap
  CAT_POOL=$(_list_at "$pools" "$si")
  [[ -z "$CAT_POOL" ]] && CAT_POOL="$fmt.$sku.$model"
  dep=${sdep:-$mdep}; dep=${dep:0:10}
  today=$(today_utc)
  if [[ -n "$dep" ]]; then
    soon=$(date_plus_days "$today" 90)
    if [[ ! "$dep" > "$today" ]]; then
      _cat_r FAIL "$area" "$label retirement" "$model $ver ($sku) retired on $dep"
      blocking=1
    elif [[ -n "$soon" && ! "$dep" > "$soon" ]]; then
      _cat_r WARN "$area" "$label retirement" "$model $ver ($sku) retires on $dep (within 90 days)"
    fi
  fi
  if [[ -n "$cap" && -n "$max" ]] && ! num_le "$cap" "$max"; then
    _cat_r FAIL "$area" "$label capacity" "requested capacity $cap exceeds the maximum $max for $sku in $region"
    blocking=1
  fi
  if (( ! blocking )); then
    _cat_r PASS "$area" "$label catalog" "$model $ver ($fmt) $sku capacity ${cap:-default} (max ${max:-n/a}) available in $region${life:+ [$life]}"
  fi
  local is_fw=0
  [[ "${fmt,,}" == "fireworks" || "$model" == FW-* || "$model" == fw-* ]] && is_fw=1
  if region_is_eu "$region"; then
    if (( is_fw )); then
      _cat_r WARN "$area" "$label data boundary" "Fireworks models on Foundry are excluded from the EU Data Boundary ($region)"
    elif [[ "$sku" == Global* ]]; then
      _cat_r WARN "$area" "$label data boundary" "$sku may process data outside the EU Data Boundary - use DataZoneStandard or Standard to stay in the EU"
    fi
  fi
  if [[ "$sku" == DataZone* ]]; then
    if (( is_fw )) && ! region_is_us "$region"; then
      _cat_r FAIL "$area" "$label data zone" "DataZone deployments of Fireworks models are US-only ($region is not a US region)"
      blocking=1
    elif ! region_is_us "$region" && ! region_is_eu "$region"; then
      _cat_r FAIL "$area" "$label data zone" "DataZone SKUs exist only in US and EU data zones ($region)"
      blocking=1
    fi
  fi
  return "$blocking"
}

_cat_r() { [[ -n "${CAT_QUIET:-}" ]] && return 0; add_result "$@"; }

# ----------------------------------------------------------------------------------------------------------
# Foundry provisioning (production type foundry, foundry / fireworks-foundry / baseten-foundry candidates and
# the judge type foundry)
# ----------------------------------------------------------------------------------------------------------
judge_account() { cfg_get judge.foundry_account_name "$(cfg_get production.foundry_account_name)"; }
judge_rg() { cfg_get judge.foundry_resource_group "$(cfg_get production.foundry_resource_group)"; }

# foundry_targets_load -> parallel arrays (production, provisioned candidates, judge) T_ROLE T_ADDR T_RG T_ACCT T_PROJ T_LOC T_DEP T_MODEL T_FMT T_VER T_SKU
# T_CAP T_CREATE (true|false). T_ADDR = Terraform address of the deployment when UMBRA owns it.
foundry_targets_load() {
  T_ROLE=(); T_ADDR=(); T_RG=(); T_ACCT=(); T_PROJ=(); T_LOC=(); T_DEP=(); T_MODEL=(); T_FMT=(); T_VER=(); T_SKU=(); T_CAP=(); T_CREATE=()
  if [[ "$(cfg_get production.type foundry)" == "foundry" ]]; then
    T_ROLE+=(production); T_ADDR+=("azurerm_cognitive_deployment.production[0]")
    T_RG+=("$(cfg_get production.foundry_resource_group)"); T_ACCT+=("$(cfg_get production.foundry_account_name)")
    T_PROJ+=("$(cfg_get production.project_name)"); T_LOC+=("$(production_location)")
    T_DEP+=("$(cfg_get production.deployment_name)"); T_MODEL+=("$(cfg_get production.model_name)")
    T_FMT+=("$(cfg_get production.model_format OpenAI)"); T_VER+=("$(cfg_get production.model_version)")
    T_SKU+=("$(cfg_get production.sku GlobalStandard)"); T_CAP+=("$(cfg_get production.capacity 1)")
    T_CREATE+=("$(cfg_bool production.create true)")
  fi
  local i n id
  n=$(cand_count)
  for ((i = 0; i < n; i++)); do
    cand_enabled "$i" && cand_is_provisioned "$i" || continue
    id=$(cand_get "$i" id)
    T_ROLE+=("candidate $id"); T_ADDR+=("module.candidates.azurerm_cognitive_deployment.candidate[\"$id\"]")
    T_RG+=("$(cand_rg "$i")"); T_ACCT+=("$(cand_account "$i")"); T_PROJ+=("$(cand_project "$i")"); T_LOC+=("$(cand_location "$i")")
    T_DEP+=("$(cand_get "$i" deployment_name)"); T_MODEL+=("$(cand_get "$i" model_name)"); T_FMT+=("$(cand_format "$i")")
    T_VER+=("$(cand_get "$i" model_version)"); T_SKU+=("$(cand_get "$i" sku GlobalStandard)"); T_CAP+=("$(cand_get "$i" capacity 50)")
    if cand_create "$i"; then T_CREATE+=(true); else T_CREATE+=(false); fi
  done
  # Judge: skipped when it uses the same deployment as production or a candidate (that target covers it).
  local jacct jdep k
  if [[ "$(cfg_get judge.type)" == "foundry" ]]; then
    jacct=$(judge_account); jdep=$(cfg_get judge.deployment_name)
    for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
      [[ "${T_ACCT[k]}/${T_DEP[k]}" == "$jacct/$jdep" ]] && return 0
    done
    T_ROLE+=(judge); T_ADDR+=("azurerm_cognitive_deployment.judge[0]")
    T_RG+=("$(judge_rg)"); T_ACCT+=("$jacct"); T_PROJ+=("$(cfg_get judge.project_name "$(cfg_get production.project_name)")")
    T_LOC+=("$(cfg_get judge.location "$(production_location)")"); T_DEP+=("$jdep")
    T_MODEL+=("$(cfg_get judge.model_name "$(cfg_get judge.model "$jdep")")"); T_FMT+=("$(cfg_get judge.model_format OpenAI)")
    T_VER+=("$(cfg_get judge.model_version)"); T_SKU+=("$(cfg_get judge.sku GlobalStandard)"); T_CAP+=("$(cfg_get judge.capacity 50)")
    T_CREATE+=("$(cfg_bool judge.create true)")
  fi
}

# format_feature <model format> -> subscription feature needed to deploy it on Foundry (empty = none)
format_feature() {
  case "$(lower "$1")" in
    fireworks) printf 'Fireworks.EnableDeploy' ;;
    baseten) printf 'Baseten.EnableDeploy' ;;
  esac
}

# foundry_feature_check <area> <feature> <label> -> PASS when Registered, FAIL otherwise (returns 1)
declare -A _FEATURE_ST=()
foundry_feature_check() {
  local area=$1 feat=$2 label=$3 st prov
  if [[ -z "${_FEATURE_ST[$feat]+x}" ]]; then
    if az_run feature show --namespace Microsoft.CognitiveServices --name "$feat" --query properties.state -o tsv; then
      _FEATURE_ST[$feat]=${AZ_OUT%$'\n'}
    else
      _FEATURE_ST[$feat]=NotRegistered
    fi
  fi
  st=${_FEATURE_ST[$feat]}
  prov=$(lower "${feat%%.*}")
  if [[ "$st" == "Registered" ]]; then
    pass "$area" "feature $feat" "Registered - needed by $label"
    return 0
  fi
  fail "$area" "feature $feat" "${st:-NotRegistered} - needed by $label: ./umbra.sh provider register --provider $prov --wait"
  return 1
}

_fp_create_allowed() {  # _fp_create_allowed <field array name> <value> [<account>] -> any target on it with create: true
  local -n _arr=$1
  local k
  for k in "${!_arr[@]}"; do
    [[ "${_arr[k]}" == "$2" && "${T_CREATE[k]}" == true && ( -z "${3:-}" || "${T_ACCT[k]}" == "$3" ) ]] && return 0
  done
  return 1
}

_fp_json_list() {  # _fp_json_list <items...> -> JSON array
  local out="" x
  for x in "$@"; do out+="${out:+, }$(json_str "$x")"; done
  printf '[%s]' "$out"
}

# foundry_provision_plan <tfvars.json> [terraform state list text]
# Checks every resource group, account, project and deployment of the Foundry targets: existing ones are reused
# (Terraform only reads them), ones already in the Terraform state stay owned by UMBRA, missing ones are created by
# Terraform when their target has create: true (FAIL otherwise). Missing deployments are validated against the
# region's model catalog. Writes {"foundry_provision": {...}} to the file. FP_NEW = resources to create now.
foundry_provision_plan() {
  local file=$1 state=${2:-} area=provision
  FP_NEW=0
  foundry_targets_load
  local -a c_rg=() c_acct=() c_proj=() c_dep=() vers=()
  local -A rg_st=() acct_st=() acct_loc=() acct_pm=() proj_st=() dep_st=()
  local umbra_rg k rg acct proj dep key loc ver st ok=0
  umbra_rg=$(cfg_get umbra.resource_group.name)
  _in_state() { [[ -n "$state" ]] && grep -Fxq -- "$1" <<< "$state"; }

  for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
    if [[ -z "${T_RG[k]}" || -z "${T_ACCT[k]}" || -z "${T_DEP[k]}" || -z "${T_MODEL[k]}" ]]; then
      fail "$area" "${T_ROLE[k]}" "needs foundry_resource_group, foundry_account_name, deployment_name and model_name"
      ok=1
    fi
  done
  (( ok )) && return 1

  # resource groups ------------------------------------------------------------------------------------------
  for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
    rg=${T_RG[k]}
    [[ -n "${rg_st[$rg]+x}" ]] && continue
    if [[ "$rg" == "$umbra_rg" ]]; then
      rg_st[$rg]=umbra; info "$area" "resource group $rg" "UMBRA resource group (umbra.resource_group)"
    elif _in_state "azurerm_resource_group.foundry[\"$rg\"]"; then
      rg_st[$rg]=managed; c_rg+=("$rg"); info "$area" "resource group $rg" "created by UMBRA (Terraform state) - kept"
    elif ! az_run group exists -n "$rg" -o tsv; then
      fail "$area" "resource group $rg" "could not check: $(az_err_summary)"; ok=1; rg_st[$rg]=error
    elif [[ "$(lower "${AZ_OUT%$'\n'}")" == "true" ]]; then
      rg_st[$rg]=existing; pass "$area" "resource group $rg" "exists - reused"
    elif _fp_create_allowed T_RG "$rg"; then
      rg_st[$rg]=create; c_rg+=("$rg"); ((FP_NEW++))
      info "$area" "resource group $rg" "missing - Terraform will create it in ${T_LOC[k]}"
    else
      rg_st[$rg]=missing; fail "$area" "resource group $rg" "not found and create: false - create it or set create: true"; ok=1
    fi
  done

  # accounts -------------------------------------------------------------------------------------------------
  for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
    acct=${T_ACCT[k]}; rg=${T_RG[k]}
    [[ -n "${acct_st[$acct]+x}" ]] && continue
    st=""
    if _in_state "azurerm_cognitive_account.foundry[\"$acct\"]"; then
      acct_st[$acct]=managed; acct_loc[$acct]=${T_LOC[k]}; acct_pm[$acct]=true; c_acct+=("$acct")
      info "$area" "account $acct" "created by UMBRA (Terraform state) - kept"
      continue
    fi
    case "${rg_st[$rg]}" in create|missing|error) st=missing ;; esac
    if [[ -z "$st" ]]; then
      if az_run cognitiveservices account show -n "$acct" -g "$rg" --query "[location, to_string(properties.allowProjectManagement)]" -o tsv; then
        az_lines
        acct_st[$acct]=existing; acct_loc[$acct]=${AZ_LINES[0]:-}; acct_pm[$acct]=$(lower "${AZ_LINES[1]:-}")
        pass "$area" "account $acct" "exists in $rg (${acct_loc[$acct]}) - reused unchanged"
        continue
      elif az_not_found; then
        st=missing
      else
        fail "$area" "account $acct" "could not read $acct in $rg: $(az_err_summary)"; ok=1; acct_st[$acct]=error
        continue
      fi
    fi
    if _fp_create_allowed T_ACCT "$acct"; then
      acct_st[$acct]=create; acct_loc[$acct]=${T_LOC[k]}; acct_pm[$acct]=true; c_acct+=("$acct"); ((FP_NEW++))
      info "$area" "account $acct" "missing - Terraform will create it in $rg (${T_LOC[k]}, kind AIServices, custom subdomain $acct)"
    else
      acct_st[$acct]=missing; fail "$area" "account $acct" "not found in $rg and create: false - create it or set create: true"; ok=1
    fi
  done

  # projects -------------------------------------------------------------------------------------------------
  for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
    proj=${T_PROJ[k]}; acct=${T_ACCT[k]}; rg=${T_RG[k]}
    [[ -z "$proj" ]] && continue
    key="$acct/$proj"
    [[ -n "${proj_st[$key]+x}" ]] && continue
    st=""
    if _in_state "azurerm_cognitive_account_project.foundry[\"$key\"]"; then
      proj_st[$key]=managed; c_proj+=("$key"); info "$area" "project $key" "created by UMBRA (Terraform state) - kept"
      continue
    fi
    case "${acct_st[$acct]}" in create|missing|error) st=missing ;; esac
    if [[ -z "$st" ]]; then
      if az_run resource show -g "$rg" --namespace Microsoft.CognitiveServices --parent "accounts/$acct" --resource-type projects -n "$proj" --query id -o tsv; then
        proj_st[$key]=existing; pass "$area" "project $key" "exists - reused"
        continue
      elif az_not_found; then
        st=missing
      else
        fail "$area" "project $key" "could not read: $(az_err_summary)"; ok=1; proj_st[$key]=error
        continue
      fi
    fi
    proj_st[$key]=missing
    if ! _fp_create_allowed T_PROJ "$proj" "$acct"; then
      fail "$area" "project $key" "not found and create: false - create it, remove project_name or set create: true"; ok=1
    elif [[ "${acct_pm[$acct]}" != "true" ]]; then
      fail "$area" "project $key" "missing, but account $acct does not allow projects (allowProjectManagement false) - enable it, use another account or remove project_name"; ok=1
    else
      proj_st[$key]=create; c_proj+=("$key"); ((FP_NEW++))
      info "$area" "project $key" "missing - Terraform will create it"
    fi
  done

  # deployments ----------------------------------------------------------------------------------------------
  for ((k = 0; k < ${#T_ROLE[@]}; k++)); do
    acct=${T_ACCT[k]}; rg=${T_RG[k]}; dep=${T_DEP[k]}; key="$acct/$dep"
    if [[ -n "${dep_st[$key]+x}" ]]; then
      fail "$area" "deployment $key" "${T_ROLE[k]}: deployment already used by another model - deployment names must be distinct"; ok=1
      continue
    fi
    st=""; ver=""
    if _in_state "${T_ADDR[k]}"; then
      dep_st[$key]=managed; c_dep+=("$key")
      if [[ -z "${T_VER[k]}" ]] && az_run cognitiveservices account deployment show -n "$acct" -g "$rg" --deployment-name "$dep" --query properties.model.version -o tsv; then
        ver=${AZ_OUT%$'\n'}
        [[ -n "$ver" ]] && vers+=("$key" "$ver")
      fi
      info "$area" "deployment $key" "${T_ROLE[k]}: created by UMBRA (Terraform state) - kept"
      continue
    fi
    case "${acct_st[$acct]}" in create|missing|error) st=missing ;; esac
    if [[ -z "$st" ]]; then
      if az_run cognitiveservices account deployment show -n "$acct" -g "$rg" --deployment-name "$dep" --query properties.provisioningState -o tsv; then
        dep_st[$key]=existing; st=${AZ_OUT%$'\n'}
        if [[ "$st" == "Failed" ]]; then
          fail "$area" "deployment $key" "${T_ROLE[k]}: exists but provisioning state is Failed - fix or delete it (UMBRA never modifies existing deployments)"; ok=1
        elif [[ -n "$st" && "$st" != "Succeeded" ]]; then
          warn "$area" "deployment $key" "${T_ROLE[k]}: exists, provisioning state $st - reused unchanged"
        else
          pass "$area" "deployment $key" "${T_ROLE[k]}: exists - reused unchanged"
        fi
        continue
      elif az_not_found; then
        st=missing
      else
        fail "$area" "deployment $key" "${T_ROLE[k]}: could not read: $(az_err_summary)"; ok=1; dep_st[$key]=error
        continue
      fi
    fi
    dep_st[$key]=missing
    if [[ "${T_CREATE[k]}" != true ]]; then
      fail "$area" "deployment $key" "${T_ROLE[k]}: not found and create: false - create it or set create: true"; ok=1
      continue
    fi
    if ! is_int "${T_CAP[k]}" || ! num_le 1 "${T_CAP[k]}"; then
      fail "$area" "deployment $key" "${T_ROLE[k]}: capacity must be an integer >= 1"; ok=1
      continue
    fi
    local feat
    feat=$(format_feature "${T_FMT[k]}")
    if [[ -n "$feat" ]] && ! foundry_feature_check "$area" "$feat" "${T_ROLE[k]} ($key)"; then
      ok=1
      continue
    fi
    loc=${acct_loc[$acct]:-${T_LOC[k]}}
    if ! catalog_check "$area" "${T_ROLE[k]} $dep" "$loc" "${T_MODEL[k]}" "${T_FMT[k]}" "${T_VER[k]}" "${T_SKU[k]}" "${T_CAP[k]}" || [[ -z "$CAT_VERSION" ]]; then
      fail "$area" "deployment $key" "${T_ROLE[k]}: cannot be created - resolve the catalog errors above"; ok=1
      continue
    fi
    dep_st[$key]=create; c_dep+=("$key"); ((FP_NEW++))
    [[ -z "${T_VER[k]}" ]] && vers+=("$key" "$CAT_VERSION")
    info "$area" "deployment $key" "${T_ROLE[k]}: missing - Terraform will create ${T_MODEL[k]} $CAT_VERSION (${T_FMT[k]}) ${T_SKU[k]} capacity ${T_CAP[k]}"
  done

  local vjson="" j
  for ((j = 0; j < ${#vers[@]}; j += 2)); do vjson+="${vjson:+, }$(json_str "${vers[j]}"): $(json_str "${vers[j+1]}")"; done
  mkdir -p "$(dirname "$file")"
  {
    printf '{\n  "foundry_provision": {\n'
    printf '    "resource_groups": %s,\n' "$(_fp_json_list "${c_rg[@]}")"
    printf '    "accounts": %s,\n' "$(_fp_json_list "${c_acct[@]}")"
    printf '    "projects": %s,\n' "$(_fp_json_list "${c_proj[@]}")"
    printf '    "deployments": %s,\n' "$(_fp_json_list "${c_dep[@]}")"
    printf '    "model_versions": {%s}\n  }\n}\n' "$vjson"
  } > "$file"
  if (( ! ok )); then
    if (( FP_NEW )); then info "$area" "summary" "$FP_NEW Foundry resource(s) to create - written to $file"
    else pass "$area" "summary" "every Foundry resource exists - written to $file"; fi
  fi
  return "$ok"
}
# ----------------------------------------------------------------------------------------------------------
# Policy XML helpers (reference render_policies.py equivalent, grep/Bash only)
# ----------------------------------------------------------------------------------------------------------
# xml_strip_expressions <text> -> XS  (APIM C# expressions @(...) / @{...} are not well-formed XML)
xml_strip_expressions() {
  local LC_ALL=C
  local s=$1 out="" pre ch oc cc depth j q n
  while [[ "$s" == *'@'* ]]; do
    pre=${s%%@*}
    out+=$pre
    s=${s:${#pre}}
    oc=${s:1:1}
    if [[ "$oc" != '(' && "$oc" != '{' ]]; then out+='@'; s=${s:1}; continue; fi
    if [[ "$oc" == '(' ]]; then cc=')'; else cc='}'; fi
    n=${#s}; depth=0; j=1; q=""
    while (( j < n )); do
      ch=${s:j:1}
      if [[ -n "$q" ]]; then
        if [[ "$ch" == '\' ]]; then ((j += 2)); continue; fi
        [[ "$ch" == '"' ]] && q=""
      elif [[ "$ch" == '"' ]]; then q='"'
      elif [[ "$ch" == "$oc" ]]; then ((depth++))
      elif [[ "$ch" == "$cc" ]]; then ((depth--)); (( depth == 0 )) && break
      fi
      ((j++))
    done
    out+="EXPR"
    s=${s:j+1}
  done
  XS="$out$s"
}

# xml_strip_comments <text> -> XC (text without <!-- ... -->); returns 1 on an unterminated comment
xml_strip_comments() {
  local t=$1 out="" rest
  while [[ "$t" == *'<!--'* ]]; do
    out+=${t%%'<!--'*}
    rest=${t#*'<!--'}
    if [[ "$rest" != *'-->'* ]]; then XC="$out"; return 1; fi
    t=${rest#*'-->'}
  done
  XC="$out$t"
  return 0
}

# xml_check <text> -> 0 when well-formed (balanced tags, one root, no stray '<'); XML_ERR otherwise
xml_check() {
  local LC_ALL=C
  local t=$1 m tag name roots=0 pre
  local -a stack=()
  XML_ERR=""
  xml_strip_comments "$t" || { XML_ERR="unterminated comment"; return 1; }
  t=$XC
  while [[ "$t" =~ \<([^\<\>]*)\> ]]; do
    m=${BASH_REMATCH[0]}; tag=${BASH_REMATCH[1]}
    pre=${t%%"$m"*}
    if [[ "$pre" == *'<'* ]]; then XML_ERR="stray '<' before $m"; return 1; fi
    t=${t#*"$m"}
    case "$tag" in
      \?*|\!*) continue ;;
      /*)
        name=${tag#/}; name=$(trim "$name")
        if (( ${#stack[@]} == 0 )) || [[ "${stack[${#stack[@]}-1]}" != "$name" ]]; then
          XML_ERR="unexpected </$name>"; return 1
        fi
        unset "stack[${#stack[@]}-1]" ;;
      */)
        (( ${#stack[@]} == 0 )) && ((roots++)) ;;
      *)
        name=${tag%%[[:space:]]*}
        (( ${#stack[@]} == 0 )) && ((roots++))
        stack+=("$name") ;;
    esac
  done
  if [[ "$t" == *'<'* ]]; then XML_ERR="stray '<'"; return 1; fi
  if (( ${#stack[@]} > 0 )); then XML_ERR="unclosed <${stack[${#stack[@]}-1]}>"; return 1; fi
  if (( roots != 1 )); then XML_ERR="expected exactly one root element (found $roots)"; return 1; fi
  return 0
}

# xml_backend_count <text> -> max number of child elements inside any <backend> (APIM allows one)
xml_backend_count() {
  local t inner m max=0 cnt depth tag
  xml_strip_comments "$1"; t=$XC
  while [[ "$t" == *'<backend>'* ]]; do
    t=${t#*<backend>}
    inner=${t%%</backend>*}
    t=${t#*</backend>}
    cnt=0; depth=0
    while [[ "$inner" =~ \<([^\<\>]*)\> ]]; do
      m=${BASH_REMATCH[0]}; tag=${BASH_REMATCH[1]}
      inner=${inner#*"$m"}
      case "$tag" in
        /*) ((depth--)) ;;
        */) (( depth == 0 )) && ((cnt++)) ;;
        *) (( depth == 0 )) && ((cnt++)); ((depth++)) ;;
      esac
    done
    (( cnt > max )) && max=$cnt
  done
  echo "$max"
}

# ----------------------------------------------------------------------------------------------------------
# External tools (terraform, emulator, evaluator). Their console output goes to stdout in table mode and to
# stderr otherwise, so --output json stays parseable.
# ----------------------------------------------------------------------------------------------------------
run_cmd() {
  if [[ "$UMBRA_OUTPUT" == "table" ]]; then "$@"; else "$@" >&2; fi
}

cmd_string() {  # printable command line
  local a out=""
  for a in "$@"; do
    if [[ "$a" =~ ^[A-Za-z0-9_./:=@,+-]+$ ]]; then out+="$a "; else out+="'${a//\'/\'\\\'\'}' "; fi
  done
  printf '%s' "${out% }"
}

TF_DIR="$UMBRA_ROOT/infra/terraform"

require_terraform() {
  command -v terraform >/dev/null 2>&1 ||
    prereq_fail "terraform" "Terraform not found on PATH - install it: https://developer.hashicorp.com/terraform/install"
  compgen -G "$TF_DIR/*.tf" >/dev/null ||
    prereq_fail "terraform" "no Terraform configuration in $TF_DIR"
}

# pick_runtime <python|dotnet|""> -> UMBRA_LANG, UMBRA_PY ; returns 1 when the runtime is not available
pick_runtime() {
  local want=${1,,} c
  UMBRA_PY=""; UMBRA_LANG=""
  for c in python3 python; do
    if command -v "$c" >/dev/null 2>&1; then UMBRA_PY=$c; break; fi
  done
  case "$want" in
    python) [[ -n "$UMBRA_PY" ]] || return 1; UMBRA_LANG=python ;;
    dotnet) command -v dotnet >/dev/null 2>&1 || return 1; UMBRA_LANG=dotnet ;;
    "")
      if [[ -n "$UMBRA_PY" ]]; then UMBRA_LANG=python
      elif command -v dotnet >/dev/null 2>&1; then UMBRA_LANG=dotnet
      else return 1; fi ;;
    *) return 1 ;;
  esac
  return 0
}

# component_cmd <emulator|evaluator> -> COMPONENT_CMD array (prefix of the command line; PYTHONPATH exported)
component_cmd() {
  COMPONENT_CMD=()
  if [[ "$UMBRA_LANG" == "python" ]]; then
    if [[ "$1" == "emulator" ]]; then
      export PYTHONPATH="$UMBRA_ROOT/emulator/python/src${PYTHONPATH:+:$PYTHONPATH}"
      COMPONENT_CMD=("$UMBRA_PY" -m umbra_emulator)
    else
      export PYTHONPATH="$UMBRA_ROOT/evaluator/python/src${PYTHONPATH:+:$PYTHONPATH}"
      COMPONENT_CMD=("$UMBRA_PY" -m umbra_evaluator)
    fi
  else
    local proj
    if [[ "$1" == "emulator" ]]; then
      proj="$UMBRA_ROOT/emulator/dotnet/src/Umbra.Emulator"
    else
      proj="$UMBRA_ROOT/evaluator/dotnet/src/Umbra.Evaluator.Cli"
    fi
    COMPONENT_CMD=(dotnet run --project "$proj" --)
  fi
}

# monthly_requests_arg -> "--monthly-requests N" pieces in MONTHLY_ARGS when evaluation.monthly_requests is numeric
monthly_requests_arg() {
  local m
  MONTHLY_ARGS=()
  m=$(cfg_get evaluation.monthly_requests)
  if [[ "$m" =~ ^[0-9]+$ ]]; then MONTHLY_ARGS=(--monthly-requests "$m"); fi
  return 0
}

# load_env_file [file] -> sources .umbra/env (written by `umbra env`) when present
load_env_file() {
  local f=${1:-$UMBRA_STATE_DIR/env}
  [[ -f "$f" ]] || return 1
  # shellcheck disable=SC1090
  source "$f"
  return 0
}
