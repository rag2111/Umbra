"""Evaluation pipeline: captures → cells → judge → aggregates → results document (SPEC §3–8)."""
from __future__ import annotations

import os
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

from . import __version__
from . import textutil as tu
from .aggregate import build_aggregates
from .canonical import DP_COST, DP_MS, fmt_num, r4, rnd, truncate
from .config import Rubric, UmbraConfig, load_rubric
from .dataset import expected_summary, load_dataset, request_from_case
from .judge import (
    JudgeCache, LLMJudge, combine_pairwise, judge_settings, mock_pointwise, pairwise_prompt, parse_pairwise,
    parse_pointwise, pointwise_prompt, sampled, weighted,
)
from .loader import CallGroup, Capture, group_captures, iter_raw, last_user_text, organic_case_id
from .metrics import CellInput, compute as compute_metrics
from .plugins import MetricContext, load_plugins, run_plugins
from .pricing import call_cost, is_priced
from .similarity import METHOD_HASH, cosine_float, hash_similarity

SCHEMA_ID = "umbra-results/v1"
DEFAULT_DATASET = "datasets/contoso-customer-support/cases.jsonl"
PROMPT_LIMIT = 2000
ANSWER_LIMIT = 4000


@dataclass
class RunOptions:
    input: str
    out: Path
    rubric: str | None = None
    run_id: str | None = None
    dataset: str | None = None
    mock_judge: bool = False
    workers: int | None = None
    limit: int | None = None
    rejudge: bool = False
    monthly_requests: int | None = None
    plugins: list[str] = field(default_factory=list)
    entry_points: bool = True
    log: Callable[[str], None] = lambda s: print(s, file=sys.stderr)


@dataclass
class CallUnit:
    case_id: str
    correlation_id: str
    group: CallGroup
    request: dict | None
    case: dict | None
    category: str
    sort_key: tuple
    repetition: int = 0
    cells: dict[str, dict] = field(default_factory=dict)
    inputs: dict[str, CellInput] = field(default_factory=dict)
    sampled: bool = True


def now_iso() -> str:
    fixed = os.environ.get("UMBRA_FIXED_NOW")
    if fixed:
        return fixed
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_ts_ms(ts: str) -> int | None:
    if not ts:
        return None
    try:
        t = ts.strip()
        if t.endswith("Z") or t.endswith("z"):
            t = t[:-1] + "+00:00"
        d = datetime.fromisoformat(t)
        if d.tzinfo is None:
            d = d.replace(tzinfo=timezone.utc)
        return _epoch_ms(d)
    except ValueError:
        return None


def _epoch_ms(d: datetime) -> int:
    delta = d - datetime(1970, 1, 1, tzinfo=timezone.utc)
    return (delta.days * 86400 + delta.seconds) * 1000 + delta.microseconds // 1000


def resolve_dataset(cfg: UmbraConfig, opts: RunOptions, case_ids: set[str]) -> tuple[dict[str, dict], str | None, list[str]]:
    order: list[str] = []
    if opts.dataset:
        p = cfg.resolve(opts.dataset)
        ds = load_dataset(p)
        return ds, _dataset_name(p), list(ds.keys())
    p = cfg.resolve(DEFAULT_DATASET)
    if case_ids and p.exists():
        ds = load_dataset(p)
        if any(cid in ds for cid in case_ids):
            return ds, _dataset_name(p), list(ds.keys())
    return {}, None, order


def _dataset_name(p: Path) -> str:
    return p.parent.name if p.name in ("cases.jsonl", "dataset.jsonl") else p.stem


def monthly_requests(cfg: UmbraConfig, opts: RunOptions, units: list[CallUnit], n_cases: int) -> tuple[int, str, str | None]:
    if opts.monthly_requests:
        return int(opts.monthly_requests), "cli", None
    mr = cfg.evaluation.get("monthly_requests", "auto")
    if isinstance(mr, (int, float)) and not isinstance(mr, bool) and mr > 0:
        return int(mr), "config", None
    stamps = [parse_ts_ms(u.group.production.timestamp) for u in units if u.group.production]
    stamps = [s for s in stamps if s is not None]
    if len(stamps) >= 2:
        window_h = (max(stamps) - min(stamps)) / 3600000.0
        if window_h >= 1.0:
            v = int(rnd(len(units) * 720.0 / window_h, 0))
            return max(1, v), "auto", None
    v = max(1, n_cases * 1000)
    return v, "fallback", (f"monthly_requests: capture window shorter than 1 hour; projected volume falls back to "
                           f"dataset size x 1000 = {v}. Set --monthly-requests or evaluation.monthly_requests.")


def _status(c: Capture) -> str:
    if c.ok:
        return "ok"
    return "timeout" if c.timeout else "error"


class Evaluator:
    def __init__(self, cfg: UmbraConfig, opts: RunOptions):
        self.cfg = cfg
        self.opts = opts
        rubric_path = opts.rubric or cfg.judge.get("rubric") or "config/rubrics/default.yaml"
        self.rubric: Rubric = load_rubric(cfg.resolve(rubric_path))
        self.mock = opts.mock_judge or str(cfg.judge.get("type") or "") == "mock"
        self.js = judge_settings(cfg.judge, self.rubric, cfg.raw.get("production") or {}, self.mock)
        self.warnings: list[str] = []
        specs = list(opts.plugins) + list(self.rubric.plugins)
        self.plugins = load_plugins(specs, use_entry_points=opts.entry_points)
        self.llm: LLMJudge | None = None
        self.sim_method = METHOD_HASH
        if not self.mock:
            cache = JudgeCache(opts.out / "judge-cache.jsonl", opts.rejudge)
            self.llm = LLMJudge(self.js, cache, self.rubric.prompts["system"].strip())
            if self.js.embeddings_deployment:
                self.sim_method = "embedding:" + str(self.js.embeddings_deployment)
        self.judge_errors = 0

    # ------------------------------------------------------------------ loading
    def load_units(self) -> tuple[list[CallUnit], dict[str, dict], str | None]:
        groups, ignored = group_captures(iter_raw(self.opts.input))
        if ignored:
            self.warnings.append(f"{ignored} input records ignored (unknown schema, judge traces or missing correlation id).")
        no_prod = [g for g in groups.values() if g.production is None]
        if no_prod:
            self.warnings.append(f"{len(no_prod)} correlations without a production record were skipped.")
        groups_ok = [g for g in groups.values() if g.production is not None]
        case_ids = {g.case_id for g in groups_ok if g.case_id}
        dataset, ds_name, ds_order = resolve_dataset(self.cfg, self.opts, case_ids)
        ds_index = {cid: i for i, cid in enumerate(ds_order)}
        unknown_ids = sorted({cid for cid in case_ids if cid not in dataset})
        if dataset and unknown_ids:
            self.warnings.append(f"{len(unknown_ids)} case ids not found in the dataset (category 'uncategorized').")
        units: list[CallUnit] = []
        for g in groups_ok:
            p = g.production
            case = dataset.get(g.case_id) if g.case_id else None
            req = p.request
            if case is not None and (req is None or p.request_truncated):
                req = request_from_case(case)
            if g.case_id:
                cid = g.case_id
                category = str(case.get("category") or "uncategorized") if case else "uncategorized"
            else:
                cid = organic_case_id(req, g.correlation_id)
                category = "organic"
            rep = p.repetition if p.repetition is not None else 2147483647
            units.append(CallUnit(case_id=cid, correlation_id=g.correlation_id, group=g, request=req, case=case,
                                  category=category, sort_key=(rep, p.timestamp, g.correlation_id)))
        big = len(ds_index) + 1
        units.sort(key=lambda u: (ds_index.get(u.case_id, big), u.case_id, u.sort_key))
        case_order: list[str] = []
        for u in units:
            if not case_order or case_order[-1] != u.case_id:
                case_order.append(u.case_id)
        if self.opts.limit:
            keep = set(case_order[: self.opts.limit])
            units = [u for u in units if u.case_id in keep]
        rep_counter: dict[str, int] = {}
        for u in units:
            u.repetition = rep_counter.get(u.case_id, 0)
            rep_counter[u.case_id] = u.repetition + 1
            u.sampled = sampled(u.case_id, float(self.rubric.judge.get("sample_rate", 1.0)))
        return units, dataset, ds_name

    def model_order(self, units: list[CallUnit]) -> list[str]:
        seen = {mid for u in units for mid in u.group.candidates}
        order = []
        for c in self.cfg.candidates:
            if c.id in seen:
                order.append(c.id)
            elif c.enabled:
                self.warnings.append(f"Candidate '{c.id}' is configured but has no captures.")
        extra = sorted(mid for mid in seen if self.cfg.model(mid) is None)
        if extra:
            self.warnings.append("Captures for candidates not in the config (unpriced, shown by id): " + ", ".join(extra) + ".")
        return order + extra

    # ------------------------------------------------------------------ cells
    def _input(self, u: CallUnit, c: Capture, prod: Capture | None, prod_in: CellInput | None) -> CellInput:
        case = u.case or {}
        return CellInput(
            ok=c.ok, answer=tu.strip_think(c.content), tool_calls=c.tool_calls, finish_reason=c.finish_reason,
            completion_tokens=c.completion_tokens, total_ms=c.total_ms, expected=case.get("expected"),
            request=u.request, context=[str(x) for x in case.get("context") or []], category=u.category,
            role=c.role,
            prod_ok=bool(prod and prod.ok and prod_in is not None),
            prod_answer=prod_in.answer if prod_in else "",
            prod_tool_calls=prod_in.tool_calls if prod_in else [],
            prod_completion_tokens=prod.completion_tokens if prod else None,
        )

    def _cell(self, c: Capture, inp: CellInput, model_id: str, mr: int) -> dict:
        res = compute_metrics(inp, self.rubric.hard_checks)
        info = self.cfg.model(model_id)
        cost = call_cost(info.pricing if info else None, c.prompt_tokens, c.cached_tokens, c.completion_tokens, mr) if c.ok else None
        return {
            "status": _status(c),
            "http_status": c.status,
            "error": truncate(c.error, 500) if not c.ok else None,
            "answer": truncate(inp.answer, ANSWER_LIMIT) if c.ok else None,
            "tool_calls": [{"name": t["name"], "arguments": t["arguments"]} for t in c.tool_calls] if c.ok else [],
            "finish_reason": c.finish_reason,
            "latency_ms": rnd(c.total_ms, DP_MS),
            "ttft_ms": rnd(c.ttft_ms, DP_MS),
            "tokens_in": c.prompt_tokens,
            "tokens_out": c.completion_tokens,
            "tokens_cached": c.cached_tokens,
            "cost": rnd(cost, DP_COST),
            "scores": {},
            "weighted_score": None,
            "rationale": {},
            "judge_summary": None,
            "judged": False,
            "judge_error": None,
            "pairwise": None,
            "pairwise_reason": None,
            "similarity": None,
            "hard_checks": res["hard_checks"],
            "passed": False if not c.ok else None,
            "refusal": res["refusal"],
            "json_valid": res["json_valid"],
            "metrics": res["metrics"],
        }

    def build_cells(self, units: list[CallUnit], models: list[str], mr: int) -> None:
        for u in units:
            g = u.group
            p = g.production
            pin = self._input(u, p, None, None)
            u.inputs["production"] = pin
            u.cells["production"] = self._cell(p, pin, "production", mr)
            for mid in models:
                c = g.candidates.get(mid)
                if c is None:
                    continue
                inp = self._input(u, c, p, pin)
                u.inputs[mid] = inp
                u.cells[mid] = self._cell(c, inp, mid, mr)

    # ------------------------------------------------------------------ similarity
    def similarity(self, units: list[CallUnit]) -> None:
        pairs = []
        for u in units:
            pin = u.inputs["production"]
            if not pin.ok:
                continue
            ptext = tu.comparable_text(pin.answer, pin.tool_calls)
            for mid, inp in u.inputs.items():
                if mid != "production" and inp.ok:
                    pairs.append((u, mid, ptext, tu.comparable_text(inp.answer, inp.tool_calls)))
        values: list[float] | None = None
        if self.llm and self.js.embeddings_deployment:
            try:
                values = []
                for _, _, a, b in pairs:
                    va, vb = self.llm.embed([a, b])
                    values.append(cosine_float(va, vb))
            except Exception as e:  # noqa: BLE001
                self.warnings.append(f"Embeddings failed ({e}); fell back to {METHOD_HASH}.")
                self.sim_method = METHOD_HASH
                values = None
        if values is None:
            values = [hash_similarity(a, b) for _, _, a, b in pairs]
        for (u, mid, _, _), v in zip(pairs, values):
            u.cells[mid]["similarity"] = r4(v)

    # ------------------------------------------------------------------ judging
    def judge(self, units: list[CallUnit], models: list[str]) -> None:
        order = self.rubric.criterion_ids()
        tasks: list[tuple[CallUnit, str]] = []
        for u in units:
            if not u.sampled:
                continue
            for mid in ["production"] + models:
                if mid in u.cells and u.inputs[mid].ok:
                    tasks.append((u, mid))
        workers = max(1, int(self.opts.workers or self.cfg.judge.get("workers") or self.rubric.judge.get("max_workers") or 4))

        def run_point(t: tuple[CallUnit, str]):
            u, mid = t
            inp = u.inputs[mid]
            w = self.rubric.weights_for(u.category, (u.case or {}).get("rubric_overrides"))
            cell = u.cells[mid]
            if self.mock:
                exp_present = bool(inp.expected)
                if exp_present:
                    sim_ref = float(cell["metrics"]["similarity_expected"] or 0.0)
                elif mid != "production" and cell["similarity"] is not None:
                    sim_ref = float(cell["similarity"])
                else:
                    sim_ref = 1.0
                return mock_pointwise(inp, cell["metrics"], sim_ref, w, order), None
            ref = None
            if mid != "production" and u.inputs["production"].ok:
                pi = u.inputs["production"]
                ref = tu.comparable_text(pi.answer, pi.tool_calls) or "(empty answer)"
            prompt = pointwise_prompt(self.rubric, inp, w, ref)
            try:
                text = self.llm.complete(prompt)
            except Exception as e:  # noqa: BLE001
                return None, f"judge call failed: {e}"
            parsed = parse_pointwise(text, w)
            if parsed is None:
                return None, "judge returned unparseable output"
            return parsed, None

        results = self._map(run_point, tasks, workers)
        for (u, mid), (res, err) in zip(tasks, results):
            self._apply_point(u, mid, res, err, order)

        if not self.rubric.judge.get("pairwise", True):
            return
        ptasks = [(u, mid) for u in units if u.sampled for mid in models
                  if mid in u.cells and u.inputs["production"].ok]
        bias = bool(self.rubric.judge.get("position_bias_mitigation", True))
        margin = float(self.rubric.thresholds.get("pairwise_tie_margin", 0.5))

        def run_pair(t: tuple[CallUnit, str]):
            u, mid = t
            inp = u.inputs[mid]
            if not inp.ok:
                return "loss", "Candidate call failed."
            cw = u.cells[mid]["weighted_score"]
            pw = u.cells["production"]["weighted_score"]
            if self.mock:
                if cw is None or pw is None:
                    return None, None
                d = r4(cw - pw)
                if abs(d) < margin:
                    v = "tie"
                else:
                    v = "win" if d > 0 else "loss"
                return v, f"Mock judge: candidate {fmt_num(cw)} vs production {fmt_num(pw)} (delta {fmt_num(d)})."
            pi = u.inputs["production"]
            ca = tu.comparable_text(inp.answer, inp.tool_calls)
            pa = tu.comparable_text(pi.answer, pi.tool_calls)
            try:
                first = parse_pairwise(self.llm.complete(pairwise_prompt(self.rubric, inp, ca, pa)))
                second = None
                if bias:
                    second = parse_pairwise(self.llm.complete(pairwise_prompt(self.rubric, inp, pa, ca)))
            except Exception as e:  # noqa: BLE001
                return None, f"pairwise judge failed: {e}"
            if first is None or (bias and second is None):
                return None, "pairwise judge returned unparseable output"
            v = combine_pairwise(first[0], second[0] if second else None)
            return v, first[1]

        presults = self._map(run_pair, ptasks, workers)
        for (u, mid), (v, reason) in zip(ptasks, presults):
            u.cells[mid]["pairwise"] = v
            u.cells[mid]["pairwise_reason"] = reason

    def _map(self, fn, tasks, workers):
        if self.mock or workers <= 1 or len(tasks) <= 1:
            return [fn(t) for t in tasks]
        with ThreadPoolExecutor(max_workers=workers) as ex:
            return list(ex.map(fn, tasks))

    def _apply_point(self, u: CallUnit, mid: str, res: dict | None, err: str | None, order: list[str]) -> None:
        cell = u.cells[mid]
        if res is None:
            cell["judge_error"] = err
            self.judge_errors += 1
            return
        w = self.rubric.weights_for(u.category, (u.case or {}).get("rubric_overrides"))
        ws = weighted(res["scores"], w, order)
        if ws is not None and cell["hard_checks"]:
            ws = min(ws, float(self.rubric.hard_checks.get("cap_score", 2.0)))
        cell["scores"] = {k: r4(v) for k, v in res["scores"].items()}
        cell["rationale"] = dict(res["rationale"])
        cell["judge_summary"] = res["summary"] or None
        cell["weighted_score"] = r4(ws)
        cell["judged"] = ws is not None
        if ws is not None:
            if self.mock and not cell["judge_summary"]:
                cell["judge_summary"] = f"Mock judge (deterministic heuristic, not a quality measure): weighted score {fmt_num(cell['weighted_score'])}."
            cell["passed"] = cell["weighted_score"] >= float(self.rubric.thresholds["pass_score"]) and not cell["hard_checks"]

    # ------------------------------------------------------------------ plugins
    def run_plugins(self, units: list[CallUnit]) -> None:
        if not self.plugins:
            return
        for u in units:
            pin = u.inputs["production"]
            for mid, inp in u.inputs.items():
                cell = u.cells[mid]
                cap = u.group.production if mid == "production" else u.group.candidates[mid]
                ctx = MetricContext(
                    case_id=u.case_id, category=u.category, correlation_id=u.correlation_id, repetition=u.repetition,
                    model_id=mid, role=cap.role, status=cap.status, ok=cap.ok, answer=inp.answer,
                    tool_calls=inp.tool_calls, production_answer=pin.answer if pin.ok else None,
                    expected=inp.expected, request=u.request, latency_ms=cap.total_ms,
                    tokens_in=cap.prompt_tokens, tokens_out=cap.completion_tokens, metrics=cell["metrics"],
                )
                cell["metrics"]["custom"] = run_plugins(self.plugins, ctx)

    # ------------------------------------------------------------------ main
    def run(self) -> dict:
        units, dataset, ds_name = self.load_units()
        if not units:
            raise RuntimeError("no production captures found in the input")
        models = self.model_order(units)
        n_cases = len({u.case_id for u in units})
        mr, mr_method, mr_warn = monthly_requests(self.cfg, self.opts, units, n_cases)
        if mr_warn:
            self.warnings.append(mr_warn)
        self.opts.log(f"[umbra] {len(units)} calls, {n_cases} cases, models: production + {', '.join(models) or '-'}")
        self.build_cells(units, models, mr)
        self.similarity(units)
        self.opts.log(f"[umbra] judging with {'mock judge' if self.mock else self.js.type + ':' + self.js.model} ...")
        self.judge(units, models)
        if self.judge_errors:
            self.warnings.append(f"{self.judge_errors} judge calls failed; those calls are excluded from judged metrics.")
        self.run_plugins(units)
        unpriced = [mid for mid in ["production"] + models
                    if not is_priced((self.cfg.model(mid).pricing if self.cfg.model(mid) else None))]
        if unpriced:
            self.warnings.append("Unpriced models (cost and savings not computed): " + ", ".join(unpriced) + ".")
        return self.document(units, models, ds_name, mr, mr_method)

    def document(self, units: list[CallUnit], models: list[str], ds_name: str | None, mr: int, mr_method: str) -> dict:
        cases: list[dict] = []
        cat_order: list[str] = []
        cat_cases: dict[str, set] = {}
        cat_calls: dict[str, int] = {}
        for u in units:
            if not cases or cases[-1]["case_id"] != u.case_id:
                case = u.case or {}
                cases.append({
                    "case_id": u.case_id,
                    "category": u.category,
                    "difficulty": case.get("difficulty"),
                    "tags": list(case.get("tags") or []),
                    "expected_type": (case.get("expected") or {}).get("type"),
                    "prompt": truncate(last_user_text(u.request), PROMPT_LIMIT) or "",
                    "expected": expected_summary(case.get("expected")),
                    "judged": u.sampled,
                    "calls": [],
                })
            if u.category not in cat_cases:
                cat_order.append(u.category)
                cat_cases[u.category] = set()
                cat_calls[u.category] = 0
            cat_cases[u.category].add(u.case_id)
            cat_calls[u.category] += 1
            cases[-1]["calls"].append({
                "correlation_id": u.correlation_id,
                "repetition": u.repetition,
                "timestamp": u.group.production.timestamp or None,
                "production": u.cells["production"],
                "candidates": {mid: u.cells[mid] for mid in models if mid in u.cells},
            })
        aggs, summary = build_aggregates(self.cfg, self.rubric, units, models, mr, mr_method, cat_order)
        th = self.rubric.thresholds
        doc = {
            "schema": SCHEMA_ID,
            "run_id": self.opts.run_id or default_run_id(),
            "generated_at": now_iso(),
            "tool": {"name": "umbra-evaluator", "language": "python", "version": __version__},
            "config_summary": {
                "production": {"id": "production", "display_name": self.cfg.production.display_name,
                               "model": self.cfg.production.model, "provider_type": self.cfg.production.provider_type,
                               "pricing": _pricing(self.cfg.production.pricing)},
                "candidates": [
                    {"id": mid, "display_name": (self.cfg.model(mid).display_name if self.cfg.model(mid) else mid),
                     "model": (self.cfg.model(mid).model if self.cfg.model(mid) else mid),
                     "provider_type": (self.cfg.model(mid).provider_type if self.cfg.model(mid) else "external"),
                     "pricing": _pricing(self.cfg.model(mid).pricing if self.cfg.model(mid) else {})}
                    for mid in models
                ],
                "judge": {"type": self.js.type, "model": self.js.model, "mock": self.mock,
                          "pairwise": bool(self.rubric.judge.get("pairwise", True)),
                          "position_bias_mitigation": bool(self.rubric.judge.get("position_bias_mitigation", True)),
                          "sample_rate": r4(float(self.rubric.judge.get("sample_rate", 1.0))),
                          "similarity_method": self.sim_method},
                "rubric": {
                    "name": self.rubric.name, "version": self.rubric.version,
                    "criteria": [{"id": c["id"], "weight": r4(c["weight"]), "description": c["description"]}
                                 for c in self.rubric.criteria],
                    "hard_checks": {k: (r4(float(v)) if k == "cap_score" else bool(v))
                                    for k, v in self.rubric.hard_checks.items()},
                    "thresholds": _num_tree(th),
                },
                "plugins": [p.id for p in self.plugins],
            },
            "dataset": {"name": ds_name or "organic", "cases": len(cases), "calls": len(units), "categories": len(cat_order)},
            "currency": self.cfg.currency,
            "monthly_requests": {"value": mr, "method": mr_method},
            "warnings": list(self.warnings),
            "models": aggs,
            "summary": summary,
            "categories": [{"id": c, "cases": len(cat_cases[c]), "calls": cat_calls[c]} for c in cat_order],
            "cases": cases,
        }
        return doc


def _pricing(p: dict) -> dict:
    out = {}
    for k in ("input_per_1m", "output_per_1m", "cached_input_per_1m", "per_hour"):
        if p.get(k) is not None:
            out[k] = rnd(float(p[k]), 6)
    return out


def _num_tree(v: Any) -> Any:
    if isinstance(v, dict):
        return {k: _num_tree(x) for k, x in v.items()}
    if isinstance(v, bool):
        return v
    if isinstance(v, (int, float)):
        return r4(float(v)) if isinstance(v, float) else v
    return v


def default_run_id() -> str:
    fixed = os.environ.get("UMBRA_FIXED_NOW")
    if fixed:
        d = parse_ts_ms(fixed)
        if d is not None:
            return "run-" + datetime.fromtimestamp(d / 1000, tz=timezone.utc).strftime("%Y%m%d-%H%M%S")
    return "run-" + datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
