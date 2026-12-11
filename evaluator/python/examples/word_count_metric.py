"""Example UMBRA custom metric plugin.

Use it with:
    python -m umbra_evaluator run ... --plugin evaluator/python/examples/word_count_metric.py:WordCountMetric
or list it in a rubric:
    plugins: ["evaluator/python/examples/word_count_metric.py:WordCountMetric"]
or register an entry point in your own package (pyproject.toml):
    [project.entry-points."umbra.metrics"]
    word_count = "my_package.metrics:WordCountMetric"

Results land in results.json under cases[].calls[].<cell>.metrics.custom.word_count.
"""
from __future__ import annotations

import re

_WORD = re.compile(r"[A-Za-z0-9']+")


class WordCountMetric:
    id = "word_count"
    scope = "call"

    def __init__(self, max_words: int = 120):
        self.max_words = max_words

    def compute(self, ctx) -> dict:
        n = len(_WORD.findall(ctx.answer or ""))
        prod = len(_WORD.findall(ctx.production_answer or "")) if ctx.production_answer is not None else None
        return {
            "words": n,
            "within_limit": n <= self.max_words,
            "ratio_vs_production": (n / prod) if prod else None,
        }
