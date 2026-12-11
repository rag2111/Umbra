"""Semantic similarity: deterministic hashed-feature cosine (SPEC §5) or embeddings via the judge."""
from __future__ import annotations

import math

from .textutil import words

DIM = 4096
METHOD_HASH = "hash-cosine-v1"


def fnv1a32(data: bytes) -> int:
    h = 0x811C9DC5
    for b in data:
        h ^= b
        h = (h * 0x01000193) & 0xFFFFFFFF
    return h


def features(text: str) -> list[str]:
    toks = words(text)
    feats = ["w:" + t for t in toks]
    feats += ["b:" + toks[i] + " " + toks[i + 1] for i in range(len(toks) - 1)]
    for t in toks:
        p = "^" + t + "$"
        feats += ["c:" + p[i:i + 3] for i in range(len(p) - 2)]
    return feats


def hash_vector(text: str) -> list[int]:
    vec = [0] * DIM
    for f in features(text):
        vec[fnv1a32(f.encode("utf-8")) % DIM] += 1
    return vec


def cosine_int(a: list[int], b: list[int]) -> float:
    dot = 0
    na = 0
    nb = 0
    for i in range(DIM):
        dot += a[i] * b[i]
        na += a[i] * a[i]
        nb += b[i] * b[i]
    if na == 0 and nb == 0:
        return 1.0
    if na == 0 or nb == 0:
        return 0.0
    return min(1.0, float(dot) / (math.sqrt(float(na)) * math.sqrt(float(nb))))


def hash_similarity(a: str, b: str) -> float:
    return cosine_int(hash_vector(a), hash_vector(b))


def cosine_float(a: list[float], b: list[float]) -> float:
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if na == 0 or nb == 0:
        return 0.0
    return max(-1.0, min(1.0, dot / (na * nb)))
