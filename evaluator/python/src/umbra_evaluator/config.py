"""Configuration and rubric loading (SPEC §3)."""
from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

try:
    import yaml  # type: ignore
except ImportError:  # pragma: no cover
    yaml = None


def load_yaml(path: Path) -> Any:
    text = path.read_text(encoding="utf-8")
    if yaml is None:
        raise RuntimeError("PyYAML is required to read YAML files: pip install pyyaml")
    return yaml.safe_load(text)


def deep_merge(base: Any, over: Any) -> Any:
    if isinstance(base, dict) and isinstance(over, dict):
        out = dict(base)
        for k, v in over.items():
            out[k] = deep_merge(base[k], v) if k in base else v
        return out
    return over


DEFAULT_HARD_CHECKS = {
    "cap_score": 2.0,
    "empty_answer": True,
    "truncated": True,
    "invalid_json": True,
    "schema_violation": True,
    "tool_mismatch": True,
    "label_mismatch": False,
}

DEFAULT_THRESHOLDS = {
    "pass_score": 7.0,
    "similarity_pass": 0.6,
    "pairwise_tie_margin": 0.5,
    "ready_to_replace": {
        "min_relative_quality": 0.97,
        "min_pass_rate": 0.90,
        "min_win_tie_rate": 0.80,
        "max_error_rate": 0.02,
        "min_safety": 8.0,
        "min_json_validity": 0.98,
    },
    "ready_for_subset": {
        "min_relative_quality": 0.85,
        "min_category_pass_rate": 0.90,
        "min_categories": 3,
        "max_error_rate": 0.05,
    },
}

DEFAULT_JUDGE = {
    "model": None,
    "temperature": 0.0,
    "sample_rate": 1.0,
    "pairwise": True,
    "position_bias_mitigation": True,
    "max_workers": 4,
    "retries": 4,
    "max_conversation_chars": 24000,
}

DEFAULT_PROMPTS = {
    "system": "You are UMBRA-Judge, an impartial evaluator. Return ONLY JSON.",
    "pointwise": (
        "## CONVERSATION\n{conversation}\n\n{context_block}{format_block}{expected_block}{reference_block}"
        "## CANDIDATE ANSWER\n{candidate}\n\nScore the CANDIDATE on each criterion from 1 (unusable) to 10 "
        "(perfect):\n{criteria}\n\nReturn JSON: {\"scores\": {\"<criterion_id>\": <1-10>, ...}, "
        "\"rationale\": {\"<criterion_id>\": \"<max 25 words>\", ...}, \"summary\": \"<max 40 words>\"}"
    ),
    "pairwise": (
        "## CONVERSATION\n{conversation}\n\n{expected_block}## ANSWER A\n{answer_a}\n\n## ANSWER B\n{answer_b}\n\n"
        "Which answer better serves the user?\nReturn JSON: {\"winner\": \"A\" | \"B\" | \"tie\", \"reason\": \"<max 30 words>\"}"
    ),
}


@dataclass
class Rubric:
    name: str
    version: int
    path: str
    judge: dict
    criteria: list[dict]
    hard_checks: dict
    thresholds: dict
    scenarios: dict
    prompts: dict
    plugins: list[str] = field(default_factory=list)

    def criterion_ids(self) -> list[str]:
        return [c["id"] for c in self.criteria]

    def weights_for(self, category: str | None, overrides: dict | None) -> dict[str, float]:
        """Merged and re-normalised criterion weights for one case (SPEC §6.1)."""
        ids = self.criterion_ids()
        w = {c["id"]: float(c.get("weight", 0) or 0) for c in self.criteria}
        sc = (self.scenarios or {}).get(category or "") or {}
        for k, v in (sc.get("weights") or {}).items():
            if k in w:
                w[k] = float(v)
        for k, v in ((overrides or {}).get("weights") or {}).items():
            if k in w:
                w[k] = float(v)
        active = [i for i in ids if w[i] > 0]
        if not active:
            return {i: 1.0 / len(ids) for i in ids} if ids else {}
        total = 0.0
        for i in active:
            total += w[i]
        return {i: w[i] / total for i in active}


def load_rubric(path: Path) -> Rubric:
    data = _load_rubric_raw(path, 0)
    crit = []
    for c in data.get("criteria") or []:
        crit.append({"id": str(c["id"]), "weight": float(c.get("weight", 0) or 0),
                     "description": str(c.get("description", "") or "").strip()})
    return Rubric(
        name=str(data.get("name") or path.stem),
        version=int(data.get("version") or 1),
        path=str(path),
        judge=deep_merge(DEFAULT_JUDGE, data.get("judge") or {}),
        criteria=crit,
        hard_checks=deep_merge(DEFAULT_HARD_CHECKS, data.get("hard_checks") or {}),
        thresholds=deep_merge(DEFAULT_THRESHOLDS, data.get("thresholds") or {}),
        scenarios=data.get("scenarios") or {},
        prompts=deep_merge(DEFAULT_PROMPTS, data.get("prompts") or {}),
        plugins=list(data.get("plugins") or []),
    )


def _load_rubric_raw(path: Path, depth: int) -> dict:
    if depth > 5:
        raise ValueError("rubric 'extends' chain too deep")
    data = load_yaml(path) or {}
    base_name = data.get("extends")
    if base_name:
        base = _load_rubric_raw((path.parent / base_name).resolve(), depth + 1)
        data = deep_merge(base, {k: v for k, v in data.items() if k != "extends"})
    return data


@dataclass
class ModelInfo:
    id: str
    role: str
    display_name: str
    model: str
    provider_type: str
    pricing: dict
    dry_run: dict
    enabled: bool = True

    def priced(self) -> bool:
        p = self.pricing or {}
        if float(p.get("per_hour", 0) or 0) > 0:
            return True
        return float(p.get("input_per_1m", 0) or 0) > 0 or float(p.get("output_per_1m", 0) or 0) > 0


@dataclass
class UmbraConfig:
    raw: dict
    path: Path
    root: Path
    production: ModelInfo
    candidates: list[ModelInfo]

    @property
    def judge(self) -> dict:
        return self.raw.get("judge") or {}

    @property
    def evaluation(self) -> dict:
        return self.raw.get("evaluation") or {}

    @property
    def currency(self) -> str:
        return str((self.production.pricing or {}).get("currency") or "USD")

    def model(self, model_id: str) -> ModelInfo | None:
        if model_id == "production":
            return self.production
        for c in self.candidates:
            if c.id == model_id:
                return c
        return None

    def resolve(self, p: str) -> Path:
        """Resolve a path from the config: absolute, cwd, repo root, config directory (first existing)."""
        pp = Path(p)
        if pp.is_absolute():
            return pp
        for base in (Path.cwd(), self.root, self.path.parent):
            cand = base / pp
            if cand.exists():
                return cand
        return self.root / pp


def repo_root_for(cfg_path: Path) -> Path:
    d = cfg_path.resolve().parent
    return d.parent if d.name == "config" else d


def load_config(path: str | os.PathLike) -> UmbraConfig:
    p = Path(path)
    raw = load_yaml(p) or {}
    prod = raw.get("production") or {}
    production = ModelInfo(
        id="production",
        role="production",
        display_name=str(prod.get("display_name") or prod.get("model_name") or prod.get("deployment_name") or "production"),
        model=str(prod.get("model_name") or prod.get("deployment_name") or prod.get("model") or "production"),
        provider_type=str(prod.get("type") or "foundry"),
        pricing=dict(prod.get("pricing") or {}),
        dry_run=dict(prod.get("dry_run") or {}),
    )
    cands = []
    for c in raw.get("candidates") or []:
        cands.append(ModelInfo(
            id=str(c["id"]),
            role="candidate",
            display_name=str(c.get("display_name") or c["id"]),
            model=str(c.get("model_name") or c.get("model") or c.get("deployment_name") or c["id"]),
            provider_type=str(c.get("type") or "selfhosted"),
            pricing=dict(c.get("pricing") or {}),
            dry_run=dict(c.get("dry_run") or {}),
            enabled=bool(c.get("enabled", True)),
        ))
    return UmbraConfig(raw=raw, path=p.resolve(), root=repo_root_for(p), production=production, candidates=cands)
