"""Tiny YAML-subset reader (stdlib only) for umbra.config.yaml.

Supported: block mappings, block lists (``- x`` and ``- key: value``), flow maps ``{ a: 1, b: [x, y] }``,
flow lists, quoted / plain scalars, comments. Not supported: anchors, aliases, multi-line scalars.
PyYAML is used instead when it is installed.
"""
from __future__ import annotations

import re
from typing import Any

_INT = re.compile(r"^[-+]?[0-9]+$")
_FLOAT = re.compile(r"^[-+]?([0-9]+\.[0-9]*|\.[0-9]+|[0-9]+)([eE][-+]?[0-9]+)?$")


def _strip_comment(line: str) -> str:
    out = []
    q = None
    for i, ch in enumerate(line):
        if q:
            out.append(ch)
            if ch == q and (q == "'" or line[i - 1] != "\\"):
                q = None
            continue
        if ch in "\"'" and (i == 0 or line[i - 1] in " \t:[{,-"):
            q = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t"):
            break
        out.append(ch)
    return "".join(out).rstrip()


def scalar(s: str) -> Any:
    s = s.strip()
    if s == "":
        return None
    if s[0] == '"' and s.endswith('"') and len(s) >= 2:
        return bytes(s[1:-1], "utf-8").decode("unicode_escape") if "\\" in s else s[1:-1]
    if s[0] == "'" and s.endswith("'") and len(s) >= 2:
        return s[1:-1].replace("''", "'")
    if s in ("null", "~", "Null", "NULL"):
        return None
    if s in ("true", "True", "TRUE"):
        return True
    if s in ("false", "False", "FALSE"):
        return False
    if _INT.match(s):
        return int(s)
    if _FLOAT.match(s):
        return float(s)
    return s


class _Flow:
    def __init__(self, s: str):
        self.s = s
        self.i = 0

    def ws(self):
        while self.i < len(self.s) and self.s[self.i] in " \t\r\n":
            self.i += 1

    def value(self) -> Any:
        self.ws()
        ch = self.s[self.i] if self.i < len(self.s) else ""
        if ch == "{":
            return self.mapping()
        if ch == "[":
            return self.seq()
        if ch in "\"'":
            q = ch
            j = self.i + 1
            while j < len(self.s):
                if self.s[j] == q and (q == "'" or self.s[j - 1] != "\\"):
                    break
                j += 1
            tok = self.s[self.i:j + 1]
            self.i = j + 1
            return scalar(tok)
        j = self.i
        while j < len(self.s) and self.s[j] not in ",]}":
            if self.s[j] == ":" and (j + 1 >= len(self.s) or self.s[j + 1] in " ,]}"):
                break
            j += 1
        tok = self.s[self.i:j]
        self.i = j
        return scalar(tok)

    def mapping(self) -> dict:
        self.i += 1
        out: dict = {}
        while True:
            self.ws()
            if self.s[self.i] == "}":
                self.i += 1
                return out
            k = self.value()
            self.ws()
            if self.s[self.i] != ":":
                raise ValueError(f"expected ':' in flow map: {self.s}")
            self.i += 1
            v = self.value()
            out[str(k)] = v
            self.ws()
            if self.s[self.i] == ",":
                self.i += 1

    def seq(self) -> list:
        self.i += 1
        out: list = []
        while True:
            self.ws()
            if self.s[self.i] == "]":
                self.i += 1
                return out
            out.append(self.value())
            self.ws()
            if self.s[self.i] == ",":
                self.i += 1


def _value(text: str) -> Any:
    t = text.strip()
    if t.startswith("{") or t.startswith("["):
        return _Flow(t).value()
    return scalar(t)


def _split_key(s: str) -> tuple[str, str] | None:
    q = None
    for i, ch in enumerate(s):
        if q:
            if ch == q:
                q = None
            continue
        if ch in "\"'" and i == 0:
            q = ch
        elif ch == ":" and (i + 1 == len(s) or s[i + 1] in " \t"):
            return str(scalar(s[:i])), s[i + 1:].strip()
    return None


def loads(text: str) -> Any:
    lines = []
    for raw in text.splitlines():
        if raw.strip() in ("---", "..."):
            continue
        ln = _strip_comment(raw)
        if ln.strip():
            lines.append((len(ln) - len(ln.lstrip(" ")), ln.strip()))
    pos = 0

    def block(indent: int) -> Any:
        nonlocal pos
        if pos >= len(lines):
            return None
        if lines[pos][1].startswith("- ") or lines[pos][1] == "-":
            out_l: list = []
            while pos < len(lines) and lines[pos][0] == indent and (lines[pos][1].startswith("- ") or lines[pos][1] == "-"):
                content = lines[pos][1][1:].strip()
                item_indent = indent + 2
                if not content:
                    pos += 1
                    out_l.append(block(lines[pos][0]) if pos < len(lines) and lines[pos][0] > indent else None)
                    continue
                kv = _split_key(content) if not content.startswith(("{", "[", '"', "'")) else None
                if kv is None:
                    out_l.append(_value(content))
                    pos += 1
                    continue
                # mapping item: rewrite the first line as a key line at item indent
                lines[pos] = (item_indent, content)
                out_l.append(block(item_indent))
            return out_l
        out: dict = {}
        while pos < len(lines) and lines[pos][0] == indent:
            content = lines[pos][1]
            kv = _split_key(content)
            if kv is None:
                raise ValueError(f"cannot parse line: {content}")
            k, rest = kv
            pos += 1
            if rest:
                out[k] = _value(rest)
            elif pos < len(lines) and (lines[pos][0] > indent or (lines[pos][0] == indent and lines[pos][1].startswith("- "))):
                out[k] = block(lines[pos][0])
            else:
                out[k] = None
        return out

    return block(lines[0][0]) if lines else None


def load_yaml_text(text: str) -> Any:
    try:
        import yaml  # type: ignore
        return yaml.safe_load(text)
    except ImportError:
        return loads(text)
