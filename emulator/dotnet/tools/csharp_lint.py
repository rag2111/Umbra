#!/usr/bin/env python3
"""Stdlib-only structural lint for the C# sources (no .NET SDK needed).

Checks every *.cs file below the given roots (default: the emulator/dotnet directory):
  * (), [] and {} balance and nesting outside comments, char literals and strings
    (regular, verbatim @"", interpolated $"" / $@"" with nested holes, raw \"\"\"...\"\"\" incl. $\"\"\"),
  * unterminated strings / comments / char literals,
  * a namespace declaration in every file,
  * duplicate type names (class / struct / interface / enum / record / delegate) across the project,
    ignoring partial types,
  * well-formed XML in *.csproj files.
Exit code 0 when clean, 1 otherwise.
"""
from __future__ import annotations

import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

PAIRS = {")": "(", "]": "[", "}": "{"}


class LintError(Exception):
    pass


class Scanner:
    def __init__(self, text: str, path: str):
        self.s = text
        self.path = path
        self.code: list[str] = []  # code with strings/comments blanked (for declaration regexes)
        self.stack: list[tuple[str, int]] = []
        self.errors: list[str] = []

    def line_of(self, i: int) -> int:
        return self.s.count("\n", 0, i) + 1

    def err(self, i: int, msg: str) -> None:
        self.errors.append(f"{self.path}:{self.line_of(i)}: {msg}")

    def blank(self, a: int, b: int) -> None:
        self.code.append("".join("\n" if c == "\n" else " " for c in self.s[a:b]))

    # ------------------------------------------------------------------ code
    def scan_code(self, i: int, stop_on_brace: bool) -> int:
        """Scan code from i. If stop_on_brace, return the index of the '}' closing an interpolation hole."""
        s = self.s
        n = len(s)
        depth = 0
        while i < n:
            c = s[i]
            if c == "/" and s.startswith("//", i):
                j = s.find("\n", i)
                j = n if j < 0 else j
                self.blank(i, j)
                i = j
                continue
            if c == "/" and s.startswith("/*", i):
                j = s.find("*/", i + 2)
                if j < 0:
                    self.err(i, "unterminated block comment")
                    self.blank(i, n)
                    return n
                self.blank(i, j + 2)
                i = j + 2
                continue
            if c == "'":
                i = self.scan_char(i)
                continue
            m = re.match(r'(\$*)(@?)(\$*)("+)', s[i:i + 64]) if c in '$@"' else None
            if m and c in "$@" and i > 0 and (s[i - 1].isalnum() or s[i - 1] == "_"):
                m = None
            if m:
                dollars = len(m.group(1)) + len(m.group(3))
                verbatim = bool(m.group(2))
                quotes = len(m.group(4))
                start = i
                prefix = len(m.group(1)) + len(m.group(2)) + len(m.group(3))
                if quotes >= 3 and not verbatim:
                    i = self.scan_raw(start, start + prefix + quotes, quotes, dollars)
                elif quotes == 2 and not verbatim:
                    i = start + prefix + 2
                    self.blank(start, i)  # empty string ""
                else:
                    i = self.scan_string(start, start + prefix + 1, verbatim, dollars > 0)
                continue
            if c == "@" and i + 1 < n and (s[i + 1].isalpha() or s[i + 1] == "_"):
                self.code.append(" ")
                i += 1
                continue
            if c in "([{":
                if c == "{":
                    depth += 1
                self.stack.append((c, i))
            elif c in ")]}":
                if c == "}" and stop_on_brace and depth == 0:
                    return i
                if c == "}":
                    depth -= 1
                if not self.stack:
                    self.err(i, f"unmatched '{c}'")
                else:
                    o, oi = self.stack.pop()
                    if o != PAIRS[c]:
                        self.err(i, f"'{c}' closes '{o}' opened at line {self.line_of(oi)}")
            self.code.append(c)
            i += 1
        if stop_on_brace:
            self.err(i, "unterminated interpolation hole")
        return i

    def scan_char(self, i: int) -> int:
        s = self.s
        j = i + 1
        while j < len(s) and s[j] != "'":
            if s[j] == "\\":
                j += 2
                continue
            if s[j] == "\n":
                self.err(i, "unterminated char literal")
                return j
            j += 1
        if j >= len(s):
            self.err(i, "unterminated char literal")
            return len(s)
        self.blank(i, j + 1)
        return j + 1

    def scan_string(self, start: int, i: int, verbatim: bool, interpolated: bool) -> int:
        """i points just after the opening quote."""
        s = self.s
        n = len(s)
        seg = start
        while i < n:
            c = s[i]
            if verbatim:
                if c == '"':
                    if i + 1 < n and s[i + 1] == '"':
                        i += 2
                        continue
                    self.blank(seg, i + 1)
                    return i + 1
            else:
                if c == "\\":
                    i += 2
                    continue
                if c == "\n":
                    self.err(start, "newline in regular string literal")
                    self.blank(seg, i)
                    return i
                if c == '"':
                    self.blank(seg, i + 1)
                    return i + 1
            if interpolated and c == "{":
                if i + 1 < n and s[i + 1] == "{":
                    i += 2
                    continue
                self.blank(seg, i + 1)
                j = self.scan_code(i + 1, stop_on_brace=True)
                seg = j
                i = j + 1
                continue
            i += 1
        self.err(start, "unterminated string literal")
        self.blank(seg, n)
        return n

    def scan_raw(self, start: int, i: int, quotes: int, dollars: int) -> int:
        s = self.s
        n = len(s)
        close = '"' * quotes
        seg = start
        while i < n:
            if s.startswith(close, i):
                k = i + quotes
                while k < n and s[k] == '"':
                    k += 1
                if k - i == quotes:
                    self.blank(seg, k)
                    return k
                self.err(i, "raw string literal contains more quotes than its delimiter")
                i = k
                continue
            if dollars and s.startswith("{" * dollars, i):
                k = i
                while k < n and s[k] == "{":
                    k += 1
                if k - i == dollars:
                    self.blank(seg, k)
                    j = self.scan_code(k, stop_on_brace=True)
                    seg = j + dollars
                    i = j + dollars
                    continue
                i = k
                continue
            i += 1
        self.err(start, "unterminated raw string literal")
        self.blank(seg, n)
        return n

    def run(self) -> str:
        self.scan_code(0, stop_on_brace=False)
        for o, oi in self.stack:
            self.err(oi, f"unclosed '{o}'")
        return "".join(self.code)


TYPE_RE = re.compile(
    r"^[ \t]*((?:(?:public|internal|private|protected|static|sealed|abstract|partial|readonly|unsafe|new|file|ref)\s+)*)"
    r"(class|struct|interface|enum|record(?:\s+(?:struct|class))?|delegate\s+[\w<>\[\],.?\s]+?)\s+([A-Za-z_]\w*)",
    re.M,
)
NAMESPACE_RE = re.compile(r"^\s*namespace\s+[A-Za-z_][\w.]*\s*(;|\{|$)", re.M)


def lint_file(path: Path, types: dict[str, list[str]]) -> list[str]:
    text = path.read_text(encoding="utf-8-sig")
    sc = Scanner(text, str(path))
    code = sc.run()
    errors = list(sc.errors)
    if not NAMESPACE_RE.search(code):
        errors.append(f"{path}: no namespace declaration")
    if len(re.findall(r"^\s*namespace\s+[\w.]+\s*;", code, re.M)) > 1:
        errors.append(f"{path}: more than one file-scoped namespace")
    for m in TYPE_RE.finditer(code):
        if "partial" in m.group(1).split():
            continue
        types.setdefault(m.group(3), []).append(f"{path}:{code.count(chr(10), 0, m.start()) + 1}")
    if "\t" in text:
        errors.append(f"{path}: contains tab characters")
    return errors


def lint_project(root: Path) -> list[str]:
    errors: list[str] = []
    by_project: dict[Path, dict[str, list[str]]] = {}
    for f in sorted(root.rglob("*.cs")):
        if any(p in ("bin", "obj") for p in f.parts):
            continue
        proj = next((d for d in f.parents if any(d.glob("*.csproj"))), root)
        errors += lint_file(f, by_project.setdefault(proj, {}))
    for proj, types in by_project.items():
        for name, where in sorted(types.items()):
            if len(where) > 1:
                errors.append(f"duplicate type name '{name}' in {proj.name}: " + ", ".join(where))
    for f in sorted(root.rglob("*.csproj")):
        try:
            ET.parse(f)
        except ET.ParseError as e:
            errors.append(f"{f}: invalid XML: {e}")
    return errors


def main(argv: list[str]) -> int:
    roots = [Path(a) for a in argv] or [Path(__file__).resolve().parents[1]]
    errors: list[str] = []
    files = 0
    for r in roots:
        files += sum(1 for f in r.rglob("*.cs") if not any(p in ("bin", "obj") for p in f.parts))
        errors += lint_project(r)
    for e in errors:
        print(e)
    print(f"csharp_lint: {files} files, {len(errors)} problem(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
