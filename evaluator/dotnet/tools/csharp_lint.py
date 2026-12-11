#!/usr/bin/env python3
"""Static sanity checks for the UMBRA .NET sources (stdlib only; no compiler needed).

Checks, per *.cs file under evaluator/dotnet (bin/ and obj/ ignored):
  1. (), [] and {} balance outside comments, char literals and every string form (regular, verbatim @"",
     interpolated $"" / $@"" with code holes, raw \"\"\" literals);
  2. exactly one namespace declaration per file;
  3. no type name declared twice in the solution (partial types excepted);
  4. every `new TypeName(` / `new TypeName {` / `new TypeName[` names a type declared in the solution or an
     allow-listed BCL / package type;
  5. every `Type.Member` access on a type declared in the solution names a member declared in that type
     (or its base types declared in the solution).

Usage: python3 tools/csharp_lint.py [root]   (default root: the directory above this script)
Exit status: 0 = clean, 1 = problems found.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ALLOWED_NEW = {
    # C# keywords / primitives
    "string", "object", "int", "long", "double", "float", "decimal", "bool", "char", "byte", "short", "uint", "ulong",
    # System / collections / text / regex / IO
    "List", "Dictionary", "HashSet", "KeyValuePair", "Lazy", "Random", "Uri", "TimeSpan", "DateTime", "Exception",
    "ArgumentException", "InvalidOperationException", "KeyNotFoundException", "FileNotFoundException", "FormatException",
    "NotSupportedException", "StringBuilder", "UTF8Encoding", "Regex", "DirectoryInfo", "StreamReader", "StringWriter",
    "ParallelOptions", "ProcessStartInfo", "AssemblyName", "AssemblyDependencyResolver",
    # System.Text.Json / System.Net.Http
    "JsonDocumentOptions", "HttpClient", "HttpRequestMessage", "ByteArrayContent", "MediaTypeHeaderValue",
    # Azure SDK (Umbra.Evaluator.Azure only)
    "BlobServiceClient", "DefaultAzureCredential",
}

OBJECT_MEMBERS = {"Equals", "ReferenceEquals", "GetHashCode", "ToString", "GetType", "MemberwiseClone"}

KEYWORDS = {
    "abstract", "as", "base", "bool", "break", "byte", "case", "catch", "char", "checked", "class", "const", "continue",
    "decimal", "default", "delegate", "do", "double", "else", "enum", "event", "explicit", "extern", "false", "finally",
    "fixed", "float", "for", "foreach", "goto", "if", "implicit", "in", "int", "interface", "internal", "is", "lock",
    "long", "namespace", "new", "null", "object", "operator", "out", "override", "params", "private", "protected",
    "public", "readonly", "ref", "return", "sbyte", "sealed", "short", "sizeof", "stackalloc", "static", "string",
    "struct", "switch", "this", "throw", "true", "try", "typeof", "uint", "ulong", "unchecked", "unsafe", "ushort",
    "using", "virtual", "void", "volatile", "while", "required", "init", "get", "set", "record", "var", "async", "await",
}


class LintError(Exception):
    pass


def strip_code(src: str, path: str) -> str:
    """Replace comments and literal contents by spaces (newlines kept), leaving interpolation holes as code."""
    out: list[str] = []
    n = len(src)

    def blank(s: str) -> str:
        return "".join("\n" if c == "\n" else " " for c in s)

    def scan_code(i: int, stop_at_brace: bool) -> int:
        depth = 0
        while i < n:
            c = src[i]
            if src.startswith("//", i):
                j = src.find("\n", i)
                j = n if j < 0 else j
                out.append(blank(src[i:j]))
                i = j
                continue
            if src.startswith("/*", i):
                j = src.find("*/", i + 2)
                if j < 0:
                    raise LintError(f"{path}: unterminated block comment")
                out.append(blank(src[i:j + 2]))
                i = j + 2
                continue
            m = re.match(r'(\$+)?(@)?(\$+)?("""+)', src[i:])
            if m and (m.group(4)):
                i = scan_raw(i, len(m.group(0)) - len(m.group(4)), m.group(4))
                continue
            m = re.match(r'(\$@|@\$|\$|@)?"', src[i:])
            if m and (m.group(1) or c == '"'):
                prefix = m.group(1) or ""
                i = scan_string(i + len(m.group(0)), "$" in prefix, "@" in prefix, len(m.group(0)))
                continue
            if c == "'":
                j = i + 1
                if j < n and src[j] == "\\":
                    j += 2
                    while j < n and src[j] != "'":
                        j += 1
                else:
                    j += 1
                if j >= n or src[j] != "'":
                    raise LintError(f"{path}: bad char literal near line {src.count(chr(10), 0, i) + 1}")
                out.append("' '")
                i = j + 1
                continue
            if stop_at_brace:
                if c == "{":
                    depth += 1
                elif c == "}":
                    if depth == 0:
                        return i
                    depth -= 1
            out.append(c)
            i += 1
        if stop_at_brace:
            raise LintError(f"{path}: unterminated interpolation hole")
        return i

    def scan_string(i: int, interp: bool, verbatim: bool, prefix_len: int) -> int:
        out.append('"' if prefix_len == 1 else " " * (prefix_len - 1) + '"')
        while i < n:
            c = src[i]
            if verbatim and c == '"' and i + 1 < n and src[i + 1] == '"':
                out.append("  ")
                i += 2
                continue
            if not verbatim and c == "\\":
                out.append("  ")
                i += 2
                continue
            if c == '"':
                out.append('"')
                return i + 1
            if not verbatim and c == "\n":
                raise LintError(f"{path}: newline in string literal near line {src.count(chr(10), 0, i) + 1}")
            if interp and c == "{":
                if i + 1 < n and src[i + 1] == "{":
                    out.append("  ")
                    i += 2
                    continue
                out.append(" ")
                j = scan_code(i + 1, True)
                out.append(" ")
                i = j + 1
                continue
            if interp and c == "}" and i + 1 < n and src[i + 1] == "}":
                out.append("  ")
                i += 2
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
        raise LintError(f"{path}: unterminated string literal")

    def scan_raw(i: int, prefix_len: int, quotes: str) -> int:
        start = i + prefix_len + len(quotes)
        j = src.find(quotes, start)
        if j < 0:
            raise LintError(f"{path}: unterminated raw string literal")
        out.append('"' + blank(src[i + 1:j + len(quotes) - 1]) + '"')
        return j + len(quotes)

    scan_code(0, False)
    return "".join(out)


def check_balance(code: str, path: str, problems: list[str]) -> None:
    pairs = {")": "(", "]": "[", "}": "{"}
    stack: list[tuple[str, int]] = []
    line = 1
    for c in code:
        if c == "\n":
            line += 1
        elif c in "([{":
            stack.append((c, line))
        elif c in ")]}":
            if not stack or stack[-1][0] != pairs[c]:
                opener = f"'{stack[-1][0]}' from line {stack[-1][1]}" if stack else "nothing"
                problems.append(f"{path}:{line}: unbalanced '{c}' (open: {opener})")
                return
            stack.pop()
    if stack:
        problems.append(f"{path}:{stack[-1][1]}: unclosed '{stack[-1][0]}'")


TYPE_DECL = re.compile(r"\b(partial\s+)?(?:static\s+|sealed\s+|abstract\s+|readonly\s+|ref\s+)*"
                       r"(class|struct|interface|enum|record(?:\s+(?:class|struct))?)\s+([A-Za-z_][A-Za-z0-9_]*)")
NAMESPACE = re.compile(r"(?m)^\s*namespace\s+([A-Za-z_][A-Za-z0-9_.]*)\s*[;{]")
MEMBER = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^<>;{}()]*(?:<[^<>;{}()]*>[^<>;{}()]*)*>)?\s*(?:\(|\{|=>|=|;)")


class TypeInfo:
    def __init__(self, name: str, path: str, partial: bool, bases: list[str]):
        self.name = name
        self.path = path
        self.partial = partial
        self.bases = bases
        self.members: set[str] = set()


def collect_types(code: str, path: str, types: dict[str, list[TypeInfo]]) -> None:
    """Find type declarations and their direct members using brace depth on the stripped code."""
    stack: list[tuple[TypeInfo | None, int]] = []  # (type, depth of its body)
    depth = 0
    chunk_start = 0
    pending: TypeInfo | None = None
    i = 0
    while i < len(code):
        c = code[i]
        if c in "{;}":
            chunk = code[chunk_start:i]
            body_owner = stack[-1][0] if stack and stack[-1][1] == depth else None
            m = TYPE_DECL.search(chunk)
            if m:
                name = m.group(3)
                rest = chunk[m.end():]
                bases = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", rest.split(":", 1)[1]) if ":" in rest.split("(", 1)[0] else []
                info = TypeInfo(name, path, bool(m.group(1)), bases)
                pm = re.match(r"\s*(?:<[^>]*>)?\s*\(([^)]*)\)", rest)
                if pm:
                    for param in pm.group(1).split(","):
                        ids = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", param.split("=", 1)[0])
                        if ids:
                            info.members.add(ids[-1])
                types.setdefault(name, []).append(info)
                if body_owner is not None:
                    body_owner.members.add(name)
                if c == "{":
                    pending = info
            elif body_owner is not None:
                text = chunk + c
                for mm in MEMBER.finditer(text):
                    if mm.group(1) in KEYWORDS:
                        continue
                    prefix = text[:mm.start()]
                    if prefix.count("(") == prefix.count(")"):
                        body_owner.members.add(mm.group(1))
                        break
                # also catch "Type Name = value;" where MEMBER matched the type of a generic
                for fm in re.finditer(r"([A-Za-z_][A-Za-z0-9_]*)\s*(?:=|;|=>)", chunk + c):
                    if fm.group(1) not in KEYWORDS:
                        body_owner.members.add(fm.group(1))
                        break
            if c == "{":
                depth += 1
                if pending is not None:
                    stack.append((pending, depth))
                    pending = None
                else:
                    stack.append((None, -1))
            elif c == "}":
                depth -= 1
                if stack:
                    stack.pop()
            chunk_start = i + 1
        i += 1


NEW_RE = re.compile(r"\bnew\s+([A-Za-z_][A-Za-z0-9_.]*)")


def check_new(code: str, path: str, declared: set[str], problems: list[str]) -> None:
    for m in NEW_RE.finditer(code):
        name = m.group(1).split(".")[-1]
        j = m.end()
        if j < len(code) and code[j] == "<":
            d = 0
            while j < len(code):
                if code[j] == "<":
                    d += 1
                elif code[j] == ">":
                    d -= 1
                    if d == 0:
                        j += 1
                        break
                j += 1
        while j < len(code) and code[j] in " \t\r\n?":
            j += 1
        if j < len(code) and code[j] in "({[":
            if name not in declared and name not in ALLOWED_NEW and not re.fullmatch(r"T(?:[A-Z][A-Za-z0-9_]*)?", name):
                line = code.count("\n", 0, m.start()) + 1
                problems.append(f"{path}:{line}: 'new {m.group(1)}' is neither declared in the solution nor allow-listed")


ACCESS = re.compile(r"(?<![.\w])([A-Z][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)")


def all_members(name: str, types: dict[str, list[TypeInfo]], seen: set[str] | None = None) -> set[str]:
    seen = seen or set()
    if name in seen:
        return set()
    seen.add(name)
    out: set[str] = set()
    for t in types.get(name, []):
        out |= t.members
        for b in t.bases:
            out |= all_members(b, types, seen)
    return out


def check_access(code: str, path: str, types: dict[str, list[TypeInfo]], namespaces: set[str], problems: list[str]) -> None:
    locals_ = set(re.findall(r"\b(?:var|[A-Z][A-Za-z0-9_<>?,\[\] ]*)\s+([A-Z][A-Za-z0-9_]*)\s*(?:=|;|\bin\b)", code))
    for m in ACCESS.finditer(code):
        tname, member = m.group(1), m.group(2)
        if tname not in types or tname in namespaces or tname in locals_:
            continue
        if member in OBJECT_MEMBERS:
            continue
        if member not in all_members(tname, types):
            line = code.count("\n", 0, m.start()) + 1
            problems.append(f"{path}:{line}: '{tname}.{member}': no member '{member}' declared in {tname}")


def main(argv: list[str]) -> int:
    root = Path(argv[1]) if len(argv) > 1 else Path(__file__).resolve().parent.parent
    files = sorted(p for p in root.rglob("*.cs") if not ({"bin", "obj"} & set(p.relative_to(root).parts)))
    problems: list[str] = []
    stripped: dict[Path, str] = {}
    types: dict[str, list[TypeInfo]] = {}
    namespaces: set[str] = set()
    for f in files:
        rel = f.relative_to(root).as_posix()
        try:
            code = strip_code(f.read_text(encoding="utf-8"), rel)
        except LintError as e:
            problems.append(str(e))
            continue
        stripped[f] = code
        check_balance(code, rel, problems)
        ns = NAMESPACE.findall(code)
        if len(ns) != 1:
            problems.append(f"{rel}: expected exactly one namespace declaration, found {len(ns)}")
        for n in ns:
            namespaces.update(n.split("."))
        collect_types(code, rel, types)
    for name, infos in sorted(types.items()):
        non_partial = [t for t in infos if not t.partial]
        if len(infos) > 1 and (len(non_partial) > 1 or len({t.path for t in infos}) > 1 and non_partial):
            where = ", ".join(sorted({t.path for t in infos}))
            problems.append(f"duplicate type name '{name}' declared in {where}")
    declared = set(types)
    for f, code in stripped.items():
        rel = f.relative_to(root).as_posix()
        check_new(code, rel, declared, problems)
        check_access(code, rel, types, namespaces, problems)
    for p in problems:
        print(p)
    print(f"csharp_lint: {len(files)} files, {len(types)} types, {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
