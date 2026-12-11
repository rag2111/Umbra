"""Small, dependency-free JSON Schema validator (draft 2020-12 subset, SPEC §4.5).

Supported keywords: type (string or list), enum, const, properties, required, additionalProperties
(bool or schema), items (schema), minItems, maxItems, minLength, maxLength, minimum, maximum,
exclusiveMinimum, exclusiveMaximum, pattern, anyOf, oneOf, allOf, $ref (local "#/..." pointers).
Every other keyword (format, description, $id, ...) is ignored.
"""
from __future__ import annotations

import re
from typing import Any


def _is_type(value: Any, t: str) -> bool:
    if t == "null":
        return value is None
    if t == "boolean":
        return isinstance(value, bool)
    if t == "integer":
        if isinstance(value, bool):
            return False
        return isinstance(value, int) or (isinstance(value, float) and value.is_integer())
    if t == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if t == "string":
        return isinstance(value, str)
    if t == "array":
        return isinstance(value, list)
    if t == "object":
        return isinstance(value, dict)
    return True


def _eq(a: Any, b: Any) -> bool:
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return float(a) == float(b)
    return a == b


class Validator:
    def __init__(self, root: dict):
        self.root = root

    def _resolve(self, ref: str) -> dict:
        if not ref.startswith("#"):
            raise ValueError(f"only local $ref supported: {ref}")
        node: Any = self.root
        for part in [p for p in ref[1:].split("/") if p]:
            node = node[part.replace("~1", "/").replace("~0", "~")]
        return node

    def errors(self, instance: Any, schema: dict | bool | None = None, path: str = "$") -> list[str]:
        if schema is None:
            schema = self.root
        out: list[str] = []
        self._validate(instance, schema, path, out)
        return out

    def _validate(self, v: Any, s: dict | bool, path: str, out: list[str]) -> None:
        if s is True or s == {}:
            return
        if s is False:
            out.append(f"{path}: not allowed")
            return
        if "$ref" in s:
            self._validate(v, self._resolve(s["$ref"]), path, out)
        t = s.get("type")
        if t is not None:
            types = t if isinstance(t, list) else [t]
            if not any(_is_type(v, x) for x in types):
                out.append(f"{path}: expected type {'|'.join(types)}")
                return
        if "enum" in s and not any(_eq(v, e) for e in s["enum"]):
            out.append(f"{path}: value not in enum")
        if "const" in s and not _eq(v, s["const"]):
            out.append(f"{path}: value differs from const")
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            if "minimum" in s and v < s["minimum"]:
                out.append(f"{path}: below minimum {s['minimum']}")
            if "maximum" in s and v > s["maximum"]:
                out.append(f"{path}: above maximum {s['maximum']}")
            if "exclusiveMinimum" in s and v <= s["exclusiveMinimum"]:
                out.append(f"{path}: not above exclusiveMinimum")
            if "exclusiveMaximum" in s and v >= s["exclusiveMaximum"]:
                out.append(f"{path}: not below exclusiveMaximum")
        if isinstance(v, str):
            if "minLength" in s and len(v) < s["minLength"]:
                out.append(f"{path}: shorter than minLength")
            if "maxLength" in s and len(v) > s["maxLength"]:
                out.append(f"{path}: longer than maxLength")
            if "pattern" in s and not re.search(s["pattern"], v):
                out.append(f"{path}: does not match pattern")
        if isinstance(v, dict):
            for req in s.get("required", []):
                if req not in v:
                    out.append(f"{path}: missing required property '{req}'")
            props = s.get("properties", {})
            for name, sub in props.items():
                if name in v:
                    self._validate(v[name], sub, f"{path}.{name}", out)
            ap = s.get("additionalProperties", True)
            if ap is not True:
                for name in sorted(v.keys()):
                    if name in props:
                        continue
                    if ap is False:
                        out.append(f"{path}: additional property '{name}' not allowed")
                    else:
                        self._validate(v[name], ap, f"{path}.{name}", out)
        if isinstance(v, list):
            if "minItems" in s and len(v) < s["minItems"]:
                out.append(f"{path}: fewer than minItems")
            if "maxItems" in s and len(v) > s["maxItems"]:
                out.append(f"{path}: more than maxItems")
            if "items" in s and isinstance(s["items"], (dict, bool)):
                for i, item in enumerate(v):
                    self._validate(item, s["items"], f"{path}[{i}]", out)
        for sub in s.get("allOf", []):
            self._validate(v, sub, path, out)
        if "anyOf" in s:
            if not any(not self.errors(v, sub, path) for sub in s["anyOf"]):
                out.append(f"{path}: matches none of anyOf")
        if "oneOf" in s:
            n = sum(1 for sub in s["oneOf"] if not self.errors(v, sub, path))
            if n != 1:
                out.append(f"{path}: matches {n} of oneOf (expected exactly 1)")


def validate(instance: Any, schema: dict) -> list[str]:
    return Validator(schema).errors(instance)
