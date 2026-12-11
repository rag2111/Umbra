#!/usr/bin/env python3
"""Offline static check of the UMBRA Terraform code (no terraform binary, no network; stdlib + PyYAML).

Checks
  1. Lexing: strings, heredocs, comments and ${...} interpolations; brace / bracket / paren balance per .tf file.
  2. Layout: every module has main.tf, variables.tf, outputs.tf, versions.tf (with required_providers that cover
     every resource type prefix used in the module).
  3. References: var.X declared in the module's variables.tf; local.X declared in a locals block of the module;
     resource / data references resolve to declared blocks; module.X.Y resolves to an output of module X.
  4. Module calls pass every variable without a default and no unknown argument.
  5. Both configuration files (config/umbra.config.yaml and tests/umbra.config.new.yaml) parse, and every
     local.cfg.<path> used in locals.tf outside try() exists in them (plus candidate id/type).
  6. Policies: every __PLACEHOLDER__ of the XML templates is rendered by Terraform; the renderings Terraform performs
     (candidate calls, __AUTH_CHOOSE__, external-production auth, comment stripping) produce XML that parses once the
     C# policy expressions are blanked (same approach as tests/policies/test_policies.py).
  7. Root outputs required by the scripts exist; style: no tabs, no trailing whitespace, final newline, aligned '='.

Exit code 0 = all checks passed.
"""
from __future__ import annotations

import base64
import json
import pathlib
import re
import sys
import xml.dom.minidom

import yaml

TF_ROOT = pathlib.Path(__file__).resolve().parents[1]
REPO = TF_ROOT.parents[1]
POLICIES = TF_ROOT / "policies"
CONFIGS = [REPO / "config" / "umbra.config.yaml", TF_ROOT / "tests" / "umbra.config.new.yaml"]
MODULES = ["core", "apim", "production_backend", "candidates", "capture", "dispatcher", "scoreboard_hosting", "rbac",
           "observability"]
REQUIRED_ROOT_FILES = ["versions.tf", "providers.tf", "main.tf", "variables.tf", "locals.tf", "outputs.tf",
                       "terraform.tfvars.example", "backend.tf.example", "README.md"]
REQUIRED_OUTPUTS = ["apim_gateway_url", "umbra_api_path", "umbra_api_base_url", "subscription_key_instructions",
                    "scoreboard_url", "scoreboard_storage_account", "key_vault_name", "key_vault_uri",
                    "event_hub_namespace", "event_hub_name", "results_storage_account", "results_container",
                    "dispatcher_name", "dispatcher_hosting", "dispatcher_publish_command", "resource_group_name",
                    "application_insights_name", "log_analytics_workspace_id", "candidate_backends", "created_by_umbra"]
META_ARGS = {"source", "version", "count", "for_each", "depends_on", "providers"}
PROVIDER_PREFIXES = {"azurerm": "azurerm", "azapi": "azapi", "random": "random"}

errors: list[str] = []
passed: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


# ---------------------------------------------------------------------------------------------------------------------
# 1. Lexer: returns a "masked" copy (same length) where comments and literal string/heredoc text are blanked but
#    interpolated expressions are kept. ${ and its closing } are blanked too, so the remaining braces are code braces.
# ---------------------------------------------------------------------------------------------------------------------
def mask_hcl(text: str, name: str) -> str:
    out = list(text)
    n = len(text)
    i = 0
    stack: list[tuple] = [("code", 0)]  # ("code", depth) | ("interp", depth) | ("string",) | ("heredoc", marker)
    line_start = True

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        top = stack[-1]
        ch = text[i]
        kind = top[0]
        if kind in ("code", "interp"):
            if ch == "#" or text.startswith("//", i):
                j = text.find("\n", i)
                j = n if j < 0 else j
                blank(i, j)
                i = j
                continue
            if text.startswith("/*", i):
                j = text.find("*/", i + 2)
                if j < 0:
                    fail(f"{name}: unterminated /* comment")
                    j = n
                blank(i, j + 2)
                i = j + 2
                continue
            if ch == '"':
                stack.append(("string",))
                blank(i, i + 1)
                i += 1
                continue
            m = re.match(r"<<-?([A-Za-z_][A-Za-z0-9_]*)[ \t]*\n", text[i:])
            if m:
                stack.append(("heredoc", m.group(1)))
                blank(i, i + m.end())
                i += m.end()
                line_start = True
                continue
            if ch == "{":
                stack[-1] = (kind, top[1] + 1)
            elif ch == "}":
                if kind == "interp" and top[1] == 0:
                    stack.pop()
                    blank(i, i + 1)
                    i += 1
                    continue
                stack[-1] = (kind, top[1] - 1)
            i += 1
            continue
        if kind == "string":
            if ch == "\\":
                blank(i, i + 2)
                i += 2
                continue
            if text.startswith("$${", i) or text.startswith("%%{", i):
                blank(i, i + 3)
                i += 3
                continue
            if text.startswith("${", i) or text.startswith("%{", i):
                stack.append(("interp", 0))
                blank(i, i + 2)
                i += 2
                continue
            if ch == '"':
                stack.pop()
                blank(i, i + 1)
                i += 1
                continue
            if ch == "\n":
                fail(f"{name}: newline inside a quoted string (line {text.count(chr(10), 0, i) + 1})")
                stack.pop()
                i += 1
                continue
            blank(i, i + 1)
            i += 1
            continue
        if kind == "heredoc":
            if line_start:
                j = text.find("\n", i)
                j = n if j < 0 else j
                if text[i:j].strip() == top[1]:
                    blank(i, j)
                    stack.pop()
                    i = j
                    line_start = False
                    continue
            line_start = False
            if text.startswith("$${", i) or text.startswith("%%{", i):
                blank(i, i + 3)
                i += 3
                continue
            if text.startswith("${", i) or text.startswith("%{", i):
                stack.append(("interp", 0))
                blank(i, i + 2)
                i += 2
                continue
            if ch == "\n":
                line_start = True
                i += 1
                continue
            blank(i, i + 1)
            i += 1
            continue
    if len(stack) != 1:
        fail(f"{name}: unterminated string / heredoc / interpolation at end of file (state {stack[-1][0]})")
    return "".join(out)


def check_balance(masked: str, name: str) -> None:
    pairs = {"}": "{", "]": "[", ")": "("}
    st: list[tuple[str, int]] = []
    for idx, ch in enumerate(masked):
        if ch in "{[(":
            st.append((ch, idx))
        elif ch in "}])":
            line = masked.count("\n", 0, idx) + 1
            if not st:
                fail(f"{name}:{line}: unexpected '{ch}'")
                return
            if st[-1][0] != pairs[ch]:
                fail(f"{name}:{line}: '{ch}' closes '{st[-1][0]}' opened on line {masked.count(chr(10), 0, st[-1][1]) + 1}")
                return
            st.pop()
    if st:
        fail(f"{name}: unclosed '{st[-1][0]}' opened on line {masked.count(chr(10), 0, st[-1][1]) + 1}")


# ---------------------------------------------------------------------------------------------------------------------
# Parsing helpers
# ---------------------------------------------------------------------------------------------------------------------
class TfFile:
    def __init__(self, path: pathlib.Path):
        self.path = path
        self.name = str(path.relative_to(TF_ROOT))
        self.text = path.read_text(encoding="utf-8")
        self.masked = mask_hcl(self.text, self.name)

    def block_body(self, open_idx: int) -> tuple[int, int]:
        """open_idx points at '{' in masked text; returns (start, end) of the body (exclusive of braces)."""
        depth = 0
        for k in range(open_idx, len(self.masked)):
            c = self.masked[k]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    return open_idx + 1, k
        return open_idx + 1, len(self.masked)

    def blocks(self, kind: str, nlabels: int):
        pat = re.compile(r'^[ \t]*' + kind + r'((?:[ \t]+"[^"\n]+"){' + str(nlabels) + r'})[ \t]*\{', re.M)
        for m in pat.finditer(self.text):
            labels = re.findall(r'"([^"\n]+)"', m.group(1))
            open_idx = m.end() - 1
            start, end = self.block_body(open_idx)
            yield labels, start, end


def top_level_attributes(masked: str, start: int, end: int) -> list[str]:
    names, depth = [], 0
    body = masked[start:end]
    for line in body.split("\n"):
        if depth == 0:
            m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_-]*)\s*=(?!=)", line)
            if m:
                names.append(m.group(1))
        depth += line.count("{") + line.count("[") + line.count("(") - line.count("}") - line.count("]") - line.count(")")
    return names


def load_dir(d: pathlib.Path) -> list[TfFile]:
    return [TfFile(p) for p in sorted(d.glob("*.tf"))]


def declared(files: list[TfFile]):
    variables, var_defaults, outputs, locals_, resources, datas, modules = {}, {}, set(), set(), set(), set(), {}
    for f in files:
        for (name,), s, e in f.blocks("variable", 1):
            variables[name] = f.name
            var_defaults[name] = bool(re.search(r"(?m)^\s*default\s*=", f.masked[s:e]))
        for (name,), s, e in f.blocks("output", 1):
            outputs.add(name)
        for _, s, e in f.blocks("locals", 0):
            locals_.update(top_level_attributes(f.masked, s, e))
        for (t, name), s, e in f.blocks("resource", 2):
            resources.add((t, name))
        for (t, name), s, e in f.blocks("data", 2):
            datas.add((t, name))
        for (name,), s, e in f.blocks("module", 1):
            src = re.search(r'(?m)^\s*source\s*=\s*"([^"]+)"', f.text[s:e])
            modules[name] = {"source": src.group(1) if src else None, "args": top_level_attributes(f.masked, s, e),
                             "file": f.name}
    return variables, var_defaults, outputs, locals_, resources, datas, modules


def check_directory(d: pathlib.Path, module_outputs: dict[str, set[str]], module_vars: dict) -> None:
    files = load_dir(d)
    variables, _, _, locals_, resources, datas, modules = declared(files)
    var_file = d / "variables.tf"
    declared_in_var_file = set(declared([TfFile(var_file)])[0]) if var_file.exists() else set()
    for f in files:
        m_text = f.masked
        for m in re.finditer(r"(?<![\w.])var\.([A-Za-z_][A-Za-z0-9_]*)", m_text):
            if m.group(1) not in declared_in_var_file:
                fail(f"{f.name}: var.{m.group(1)} is not declared in {var_file.relative_to(TF_ROOT)}")
        for m in re.finditer(r"(?<![\w.])local\.([A-Za-z_][A-Za-z0-9_]*)", m_text):
            if m.group(1) not in locals_:
                fail(f"{f.name}: local.{m.group(1)} is not declared")
        for m in re.finditer(r"(?<![\w.])((?:azurerm|azapi|random|terraform)_[a-z0-9_]+)\.([a-z0-9_]+)", m_text):
            if (m.group(1), m.group(2)) not in resources:
                fail(f"{f.name}: reference {m.group(1)}.{m.group(2)} has no resource block")
        for m in re.finditer(r"(?<![\w.])data\.([a-z0-9_]+)\.([a-z0-9_]+)", m_text):
            if (m.group(1), m.group(2)) not in datas:
                fail(f"{f.name}: reference data.{m.group(1)}.{m.group(2)} has no data block")
        for m in re.finditer(r"(?<![\w.])module\.([a-z0-9_]+)\.([a-z0-9_]+)", m_text):
            mod, out = m.group(1), m.group(2)
            if mod not in modules:
                fail(f"{f.name}: module.{mod} is not declared")
            elif out not in module_outputs.get(mod, set()):
                fail(f"{f.name}: module.{mod}.{out} is not an output of module {mod}")
    # module calls
    for name, info in modules.items():
        src = info["source"]
        target = (d / src).resolve() if src else None
        if not target or not target.is_dir():
            fail(f"{info['file']}: module {name} source {src!r} is not a directory")
            continue
        mvars = module_vars[target.name]
        args = set(info["args"]) - META_ARGS
        for a in sorted(args - set(mvars)):
            fail(f"{info['file']}: module {name} passes unknown argument {a}")
        for v, has_default in sorted(mvars.items()):
            if not has_default and v not in args:
                fail(f"{info['file']}: module {name} does not pass required variable {v}")


# ---------------------------------------------------------------------------------------------------------------------
# 5. Configuration files
# ---------------------------------------------------------------------------------------------------------------------
def cfg_paths_without_try(locals_file: TfFile) -> list[tuple[str, int]]:
    masked = locals_file.masked
    found, stack = [], []
    i = 0
    pat = re.compile(r"local\.cfg((?:\.[A-Za-z_][A-Za-z0-9_]*)+)")
    while i < len(masked):
        ch = masked[i]
        if ch == "(":
            ident = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*$", masked[:i])
            stack.append(ident.group(1) if ident else "")
        elif ch == ")":
            if stack:
                stack.pop()
        elif masked.startswith("local.cfg", i) and (i == 0 or not (masked[i - 1].isalnum() or masked[i - 1] in "._")):
            m = pat.match(masked, i)
            if m and "try" not in stack:
                found.append((m.group(1).lstrip("."), masked.count("\n", 0, i) + 1))
            if m:
                i = m.end()
                continue
        i += 1
    return found


def check_configs() -> None:
    locals_file = TfFile(TF_ROOT / "locals.tf")
    required = cfg_paths_without_try(locals_file)
    if not re.search(r"yamldecode\(file\(var\.config_path\)\)", locals_file.text):
        fail("locals.tf: cfg must be yamldecode(file(var.config_path))")
    for cfg_path in CONFIGS:
        try:
            cfg = yaml.safe_load(cfg_path.read_text(encoding="utf-8"))
        except Exception as exc:  # noqa: BLE001
            fail(f"{cfg_path}: YAML does not parse: {exc}")
            continue
        if not isinstance(cfg, dict):
            fail(f"{cfg_path}: top level is not a mapping")
            continue
        for path, line in required:
            node = cfg
            for part in path.split("."):
                if isinstance(node, dict) and part in node:
                    node = node[part]
                else:
                    fail(f"{cfg_path.name}: key {path} (locals.tf:{line}, used without try()) is missing")
                    break
        for idx, c in enumerate(cfg.get("candidates") or []):
            for key in ("id", "type"):
                if key not in c:
                    fail(f"{cfg_path.name}: candidates[{idx}] has no {key} (read without try())")
    passed.append(f"configs parse; {len(required)} required key paths present in {len(CONFIGS)} files")


# ---------------------------------------------------------------------------------------------------------------------
# 6. Policies (render like Terraform does, then parse)
# ---------------------------------------------------------------------------------------------------------------------
def strip_expressions(s: str) -> str:
    out, i = [], 0
    while i < len(s):
        if s.startswith("@(", i) or s.startswith("@{", i):
            open_c = s[i + 1]
            close_c = ")" if open_c == "(" else "}"
            depth, j, in_str = 0, i + 1, None
            while j < len(s):
                ch = s[j]
                if in_str:
                    if ch == "\\":
                        j += 2
                        continue
                    if ch == in_str:
                        in_str = None
                elif ch == '"':
                    in_str = '"'
                elif ch == open_c:
                    depth += 1
                elif ch == close_c:
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            out.append("EXPR")
            i = j + 1
        else:
            out.append(s[i])
            i += 1
    return "".join(out)


def hcl_unescape(s: str) -> str:
    return s.encode("utf-8").decode("unicode_escape").encode("latin-1").decode("utf-8") if "\\" in s else s


def hcl_regex(s: str) -> str:
    """Terraform replace(): a substring wrapped in slashes is an RE2 regex."""
    return s[1:-1]


def check_policies() -> None:
    apim_main = (TF_ROOT / "modules" / "apim" / "main.tf").read_text(encoding="utf-8")
    all_tf = "".join(p.read_text(encoding="utf-8") for p in TF_ROOT.rglob("*.tf"))
    placeholders = set()
    for f in POLICIES.glob("*.xml"):
        placeholders |= set(re.findall(r"__[A-Z_]+__", re.sub(r"(?s)<!--.*?-->", "", f.read_text(encoding="utf-8"))))
    for ph in sorted(placeholders):
        if f'"{ph}"' not in all_tf:
            fail(f"policies: placeholder {ph} is never rendered by Terraform")
    for f in POLICIES.glob("*.xml"):
        if f'"${{var.policies_dir}}/{f.name}"' not in apim_main and f.name != "existing-api-snippet.xml":
            fail(f"policies: {f.name} is not consumed by modules/apim")

    fmts = re.findall(r'format\(\s*\n\s*"((?:[^"\\]|\\.)*)"', apim_main)
    if len(fmts) != 2:
        fail(f"modules/apim/main.tf: expected 2 format() templates for __AUTH_CHOOSE__, found {len(fmts)}")
        return
    mi_tpl, header_tpl = (hcl_unescape(x) for x in fmts)
    fallback = re.search(r'auth_choose\s*=\s*length\(local\.auth_blocks\) > 0 \? join\("\\n", local\.auth_blocks\) : "((?:[^"\\]|\\.)*)"', apim_main)
    if not fallback:
        fail("modules/apim/main.tf: auth_choose fallback not found")
        return
    comment_re = re.search(r'"(/\^\\\\s\*<!--[^"]*-->\\\\s\*/)"', apim_main)
    ext = re.search(r'local\.api_policy_rendered,\s*\n\s*"((?:[^"\\]|\\.)*)",\s*\n\s*"((?:[^"\\]|\\.)*)"', apim_main)
    if not comment_re or not ext:
        fail("modules/apim/main.tf: comment-stripping or external-production regex not found")
        return
    comment_pat = hcl_regex(hcl_unescape(comment_re.group(1)))
    ext_pat, ext_repl = hcl_regex(hcl_unescape(ext.group(1))), hcl_unescape(ext.group(2))

    def parse(xml_text: str, what: str) -> None:
        try:
            xml.dom.minidom.parseString(strip_expressions(xml_text))
        except Exception as exc:  # noqa: BLE001
            fail(f"policies: rendered {what} does not parse: {exc}")

    call_tpl = (POLICIES / "umbra-candidate-call.xml").read_text(encoding="utf-8")
    shadow_tpl = (POLICIES / "fragment-umbra-shadow-capture.xml").read_text(encoding="utf-8")
    cand_tpl = (POLICIES / "umbra-candidates-api-policy.xml").read_text(encoding="utf-8")
    api_tpl = (POLICIES / "umbra-api-policy.xml").read_text(encoding="utf-8")

    candidates = [("foundry-mini", "foundry", "gpt-4.1-mini", {"temperature": 0.2}, 256, "managed_identity", "", ""),
                  ("fw-llama", "fireworks", "accounts/fireworks/models/llama", {}, 0, "header", "Authorization", "Bearer "),
                  ("vllm-onprem", "selfhosted", "mistral-small", {}, 0, "none", "", "")]
    calls = []
    for cid, ptype, model, ov, floor, *_ in candidates:
        calls.append(call_tpl.replace("__CANDIDATES_PATH__", "umbra/openai-candidates").replace("__CANDIDATE_ID__", cid)
                     .replace("__PROVIDER_TYPE__", ptype).replace("__MODEL__", model).replace("__TIMEOUT__", "120")
                     .replace("__OVERRIDES_B64__", base64.b64encode(json.dumps(ov).encode()).decode())
                     .replace("__MIN_MAX_TOKENS__", str(floor)))
    parse(shadow_tpl.replace("__CANDIDATE_CALLS__", "\n".join(calls)), "umbra-shadow-capture (apim-fanout)")
    parse(shadow_tpl.replace("__CANDIDATE_CALLS__", ""), "umbra-shadow-capture (eventhub)")

    blocks = []
    for cid, _, _, _, _, mode, header, prefix in candidates:
        if mode == "managed_identity":
            blocks.append(mi_tpl % cid)
        elif mode == "header":
            blocks.append(header_tpl % (cid, header, prefix, cid))
    stripped_cand = re.sub(comment_pat, "", cand_tpl, count=1)
    if stripped_cand.lstrip().startswith("<!--") or not stripped_cand.startswith("<policies>"):
        fail("policies: comment stripping regex leaves the candidates policy without a leading <policies>")
    parse(stripped_cand.replace("__AUTH_CHOOSE__", "\n".join(blocks)), "umbra-candidates policy")
    parse(stripped_cand.replace("__AUTH_CHOOSE__", hcl_unescape(fallback.group(1))), "umbra-candidates policy (no auth)")
    if '"umbraCandidateId", "") == "fw-llama")' not in "\n".join(blocks) or "{{umbra-cand-fw-llama-key}}" not in "\n".join(blocks):
        fail("policies: __AUTH_CHOOSE__ rendering does not produce the expected condition / named value")

    api = re.sub(comment_pat, "", api_tpl, count=1).replace("__PRODUCTION_BACKEND_ID__", "umbra-production")
    if not api.startswith("<policies>"):
        fail("policies: comment stripping regex leaves the API policy without a leading <policies>")
    parse(api, "umbra-api policy (foundry)")
    ext_api, count = re.subn(ext_pat, ext_repl.replace("\\", "\\\\"), api)
    if count != 1 or "authentication-managed-identity" in ext_api or "{{umbra-production-key}}" not in ext_api:
        fail("policies: external-production regex does not replace the managed-identity auth exactly once")
    parse(ext_api, "umbra-api policy (external)")
    passed.append(f"policies: {len(placeholders)} placeholders rendered; 6 rendered documents parse")


# ---------------------------------------------------------------------------------------------------------------------
# 7. Style (subset of terraform fmt)
# ---------------------------------------------------------------------------------------------------------------------
def check_style(f: TfFile) -> None:
    if "\t" in f.text:
        fail(f"{f.name}: contains tab characters")
    if not f.text.endswith("\n"):
        fail(f"{f.name}: no final newline")
    lines = f.text.split("\n")
    mlines = f.masked.split("\n")
    for n, line in enumerate(lines, 1):
        if line.rstrip() != line:
            fail(f"{f.name}:{n}: trailing whitespace")
    # '=' alignment of consecutive single-line attributes at the same indentation (terraform fmt behaviour)
    group: list[tuple[int, int, int, int]] = []  # (line, indent, eq column, key end column)

    def flush():
        if group:
            expected = max(g[3] for g in group) + 1
            if any(g[2] != expected for g in group):
                fail(f"{f.name}:{group[0][0]}: '=' not aligned like terraform fmt (lines {group[0][0]}-{group[-1][0]}, expected column {expected + 1})")
        group.clear()

    heredoc_marker = None
    for n, (raw, m) in enumerate(zip(lines, mlines), 1):
        if heredoc_marker:
            if raw.strip() == heredoc_marker:
                heredoc_marker = None
            continue
        attr = re.match(r"^(\s*)([A-Za-z_][A-Za-z0-9_-]*|\"[^\"]+\")(\s*)=(?![=>])", raw)
        delta = m.count("{") + m.count("[") + m.count("(") - m.count("}") - m.count("]") - m.count(")")
        # hclwrite only aligns an assignment whose right-hand side is bracket-balanced on its own line (a heredoc
        # opener counts as balanced); "x = {" / "x = concat(" ends the alignment chain and is not part of it.
        if attr and m.strip():
            indent = len(attr.group(1))
            col = len(attr.group(1)) + len(attr.group(2)) + len(attr.group(3))
            heredoc = re.search(r"<<-?[A-Za-z_]+\s*$", raw)
            if group and group[-1][1] != indent:
                flush()
            if delta > 0 and not heredoc:
                flush()
                continue
            group.append((n, indent, col, indent + len(attr.group(2))))
            if heredoc:
                flush()
                heredoc_marker = re.search(r"<<-?([A-Za-z_]+)\s*$", raw).group(1)
        else:
            flush()
    flush()


def check_indent(f: TfFile) -> None:
    """terraform fmt indentation (hclwrite formatIndent): one level per line with a net bracket increase."""
    lines, mlines = f.text.split("\n"), f.masked.split("\n")
    indents: list[int] = []
    heredoc_marker = None
    for n, (raw, m) in enumerate(zip(lines, mlines), 1):
        if heredoc_marker:
            if raw.strip() == heredoc_marker:
                heredoc_marker = None
            continue
        if not raw.strip():
            continue
        net = sum(m.count(c) for c in "{[(") - sum(m.count(c) for c in "}])")
        if net < 0:
            closed = -net
            while closed > 0 and indents:
                if closed > indents[-1]:
                    closed -= indents.pop()
                elif closed < indents[-1]:
                    indents[-1] -= closed
                    closed = 0
                else:
                    indents.pop()
                    closed = 0
        expected = 2 * len(indents)
        actual = len(raw) - len(raw.lstrip(" "))
        if actual != expected:
            fail(f"{f.name}:{n}: indentation {actual}, terraform fmt would use {expected}")
        if net > 0:
            indents.append(net)
        hd = re.search(r"<<-?([A-Za-z_][A-Za-z0-9_]*)\s*$", raw)
        if hd:
            heredoc_marker = hd.group(1)


def main() -> int:
    for f in REQUIRED_ROOT_FILES:
        if not (TF_ROOT / f).exists():
            fail(f"missing root file {f}")
    module_vars: dict[str, dict[str, bool]] = {}
    module_outputs: dict[str, set[str]] = {}
    all_files: list[TfFile] = []
    for mod in MODULES:
        d = TF_ROOT / "modules" / mod
        for req in ("main.tf", "variables.tf", "outputs.tf", "versions.tf"):
            if not (d / req).exists():
                fail(f"modules/{mod}: missing {req}")
        files = load_dir(d)
        all_files += files
        v, vd, o, *_ = declared(files)
        module_vars[mod] = vd
        module_outputs[mod] = o
        versions = (d / "versions.tf").read_text(encoding="utf-8") if (d / "versions.tf").exists() else ""
        used = set(re.findall(r'(?m)^\s*(?:resource|data)\s+"([a-z]+)_', "".join(x.text for x in files)))
        for prov in sorted(used & set(PROVIDER_PREFIXES)):
            if not re.search(r"(?s)required_providers\s*\{.*\b" + prov + r"\s*=\s*\{", versions):
                fail(f"modules/{mod}/versions.tf: required_providers lacks {prov}")
    root_files = load_dir(TF_ROOT)
    all_files += root_files
    root_modules = declared(root_files)[6]
    root_module_outputs = {name: module_outputs.get(pathlib.Path(info["source"] or "").name, set())
                           for name, info in root_modules.items()}

    for f in all_files:
        check_balance(f.masked, f.name)
        check_style(f)
        check_indent(f)
    passed.append(f"lexing / brace balance / style: {len(all_files)} .tf files")

    check_directory(TF_ROOT, root_module_outputs, module_vars)
    for mod in MODULES:
        check_directory(TF_ROOT / "modules" / mod, {}, module_vars)
    passed.append(f"references and module calls: root + {len(MODULES)} modules")

    root_outputs = declared(root_files)[2]
    for o in REQUIRED_OUTPUTS:
        if o not in root_outputs:
            fail(f"outputs.tf: required output {o} missing")
    passed.append(f"root outputs: {len(REQUIRED_OUTPUTS)} required outputs present")

    check_configs()
    check_policies()

    for p in passed:
        print(f"PASS  {p}")
    for e in errors:
        print(f"FAIL  {e}")
    print(f"\n{'OK' if not errors else 'FAILED'}: {len(errors)} error(s)")
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main())
