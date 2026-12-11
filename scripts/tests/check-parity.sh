#!/usr/bin/env bash
# Static Bash <-> PowerShell parity check (grep based, no PowerShell needed):
#   1. every scripts/bash/*.sh has a scripts/pwsh/*.ps1 counterpart (and umbra.sh <-> umbra.ps1, lib)
#   2. every long flag listed in a Bash script's usage text (lines starting with --flag) has a PascalCase
#      parameter (or alias) in the .ps1:  --resource-group -> $ResourceGroup, --rg -> 'Rg' alias
#   3. every literal table column header (add_table "...") appears in the .ps1 (same column headers)
#   4. every literal check name (pass|warn|fail|info <area> "<check>") appears in the .ps1 (same check names)
set -o pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BASH_DIR="$ROOT/scripts/bash"
PS_DIR="$ROOT/scripts/pwsh"
errors=0; checked=0

err() { echo "  MISSING $*"; errors=$((errors + 1)); }

pascal() {  # resource-group -> ResourceGroup
  local IFS=- part out=""
  for part in $1; do out+="${part^}"; done
  printf '%s' "$out"
}

has_param() {  # has_param <ps1> <PascalName>
  grep -qiE "(\\\$$2([^A-Za-z0-9_]|\$))|('$2')" "$1"
}

[[ -f "$ROOT/umbra.ps1" ]] || err "umbra.ps1"
[[ -f "$PS_DIR/lib/Common.psm1" ]] || err "scripts/pwsh/lib/Common.psm1"

for sh in "$BASH_DIR"/*.sh; do
  base=$(basename "$sh" .sh)
  ps="$PS_DIR/$base.ps1"
  if [[ ! -f "$ps" ]]; then err "scripts/pwsh/$base.ps1 (counterpart of scripts/bash/$base.sh)"; continue; fi
  # usage text = heredoc inside usage()
  usage=$(awk '/^usage\(\)/ {u=1} u && /^EOF$/ {exit} u {print}' "$sh")
  # flag-spec lines only: "--flag[, --alias, -f] [<value>]" followed by 2+ spaces (wrapped prose lines are ignored)
  spec='^[[:space:]]*--[a-z][a-z0-9-]*(,[[:space:]]*-{1,2}[a-z][a-z0-9-]*)*([[:space:]]+[^[:space:]]+)?([[:space:]]{2,}|$)'
  flags=$( { grep -E "$spec" <<< "$usage" | sed -E 's/^[[:space:]]*//; s/ {2,}.*$//'
             grep -E '^(Usage:|[[:space:]]+\./umbra\.sh|Common flags:)' <<< "$usage"; } | grep -oE -- '--[a-z][a-z0-9-]*' | sort -u)
  for f in $flags; do
    p=$(pascal "${f#--}")
    checked=$((checked + 1))
    has_param "$ps" "$p" || err "$base.ps1: parameter -$p for $f"
  done
  # literal column headers
  while IFS= read -r line; do
    rest=${line#*add_table }
    first=1
    while [[ "$rest" =~ ^[[:space:]]*\"([^\"]*)\"(.*)$ ]]; do
      h=${BASH_REMATCH[1]}; rest=${BASH_REMATCH[2]}
      if (( first )); then first=0; continue; fi
      [[ "$h" == *'$'* ]] && continue
      checked=$((checked + 1))
      grep -qF -- "'$h'" "$ps" || grep -qF -- "\"$h\"" "$ps" || err "$base.ps1: column header '$h'"
    done
  done < <(grep -E '^[[:space:]]*add_table ' "$sh")
  # literal check names
  while IFS= read -r c; do
    checked=$((checked + 1))
    grep -qF -- "'$c'" "$ps" || grep -qF -- "\"$c\"" "$ps" || err "$base.ps1: check name '$c'"
  done < <(grep -oE '(^|[;&|{][[:space:]]*|^[[:space:]]+)(pass|warn|fail|info|vfail|vwarn) [a-z]+ "[^"$]+"' "$sh" | sed -E 's/.*(pass|warn|fail|info|vfail|vwarn) [a-z]+ "([^"]+)"/\2/' | sort -u)
done

for ps in "$PS_DIR"/*.ps1; do
  [[ -f "$ps" ]] || continue
  base=$(basename "$ps" .ps1)
  [[ -f "$BASH_DIR/$base.sh" ]] || err "scripts/bash/$base.sh (counterpart of scripts/pwsh/$base.ps1)"
done

if (( errors > 0 )); then
  echo "parity: $errors problem(s) ($checked items checked)"
  exit 1
fi
echo "parity: OK ($(ls "$BASH_DIR"/*.sh | wc -l | tr -d ' ') script pairs, $checked flags / headers / check names checked)"
exit 0
