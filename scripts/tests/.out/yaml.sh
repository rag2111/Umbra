source "$1/scripts/bash/lib/common.sh"
yaml_load "$2" || { printf 'ERR %s\n' "${YAML_ERRORS[@]}"; exit 1; }
for k in "${CFG_KEYS[@]}"; do printf '%s=%s\n' "$k" "${CFG[$k]}"; done
printf 'json=%s\n' "$(cfg_to_json a.e)"
printf 'get=%s\n' "$(_json_get_bash '{"a":[{"b":"x\"y"},{"c":{"d":42,"e":null}}],"u":"\u00e9t\u00e9"}' a.1.c.d)"
printf 'str=%s\n' "$(_json_get_bash '{"a":[{"b":"x\"y\nz"}]}' a.0.b)"
printf 'uni=%s\n' "$(_json_get_bash '{"u":"\u00e9t\u00e9"}' u)"
printf 'obj=%s\n' "$(_json_get_bash '{"a":{"b":[1,2]}}' a)"
