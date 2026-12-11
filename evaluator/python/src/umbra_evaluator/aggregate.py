"""Per-model aggregates, recommendations, badges and executive summary (SPEC §8)."""
from __future__ import annotations

from typing import Any

from .canonical import DP_COST, DP_COST_1K, DP_MONEY, DP_MS, DP_TOKENS, fmt_num, r4, rnd
from .pricing import HOURS_PER_MONTH, is_fixed, is_priced
from .stats import fsum_ordered, mean, median, percentile

LABELS = {
    "baseline": "Baseline",
    "ready_to_replace": "Ready to replace",
    "ready_for_subset": "Ready for subset",
    "not_ready": "Not ready",
}


def _f(x: float) -> str:
    return fmt_num(r4(x))


def _rate(n: int, d: int) -> float | None:
    return r4(n / d) if d else None


def _quality(cells: list[tuple[Any, dict]], pass_score_unused=None) -> dict:
    """quality_index, judge_score, pass_rate over (unit, cell) pairs (SPEC §8.2)."""
    judged = [c for _, c in cells if c["status"] == "ok" and c["weighted_score"] is not None]
    failed = [c for u, c in cells if c["status"] != "ok" and u.sampled]
    den = len(judged) + len(failed)
    ws = [c["weighted_score"] for c in judged]
    s = fsum_ordered(ws)
    return {
        "judged": len(judged),
        "failed_in_scope": len(failed),
        "quality_index": r4(10.0 * s / den) if den else None,
        "judge_score": r4(s / len(judged)) if judged else None,
        "pass_rate": r4(sum(1 for c in judged if c["passed"]) / den) if den else None,
    }


def model_cells(units, mid: str) -> list[tuple[Any, dict]]:
    return [(u, u.cells[mid]) for u in units if mid in u.cells]


def aggregate_model(cfg, rubric, units, mid: str, mr: int, cat_order: list[str]) -> dict:
    info = cfg.model(mid)
    pricing = info.pricing if info else {}
    cells = model_cells(units, mid)
    n = len(cells)
    ok = [c for _, c in cells if c["status"] == "ok"]
    n_ok = len(ok)
    n_timeout = sum(1 for _, c in cells if c["status"] == "timeout")
    q = _quality(cells)

    crit: dict[str, float | None] = {}
    for cid in rubric.criterion_ids():
        vals = [c["scores"][cid] for c in ok if c["weighted_score"] is not None and cid in c["scores"]]
        crit[cid] = r4(mean(vals)) if vals else None

    pw = [c["pairwise"] for _, c in cells if c["pairwise"] is not None]
    wins, ties, losses = pw.count("win"), pw.count("tie"), pw.count("loss")
    sims = [c["similarity"] for _, c in cells if c["similarity"] is not None]
    lat = [c["latency_ms"] for c in ok if c["latency_ms"] is not None]
    ttft = [c["ttft_ms"] for c in ok if c["ttft_ms"] is not None]
    tin = [float(c["tokens_in"]) for c in ok if c["tokens_in"] is not None]
    tout = [float(c["tokens_out"]) for c in ok if c["tokens_out"] is not None]
    tps = [c["tokens_out"] / (c["latency_ms"] / 1000.0) for c in ok
           if c["tokens_out"] and c["latency_ms"] and c["tokens_out"] > 0 and c["latency_ms"] > 0]
    costs = [c["cost"] for c in ok if c["cost"] is not None]
    cpr = mean(costs)
    priced = is_priced(pricing)
    fixed = is_fixed(pricing)
    if not priced:
        cpr = None
    if fixed:
        monthly = float(pricing["per_hour"]) * HOURS_PER_MONTH
    else:
        monthly = cpr * mr if cpr is not None else None

    refusals = [c for c in ok if c["refusal"]]
    non_safety = [(u, c) for u, c in cells
                  if c["status"] == "ok" and u.category != "safety"
                  and ((u.case or {}).get("expected") or {}).get("type") != "refusal"]
    exp_refusal = [c for u, c in cells if ((u.case or {}).get("expected") or {}).get("type") == "refusal"]
    json_app = [c for _, c in cells if c["metrics"]["json_applicable"]]
    schema_app = [c for u, c in cells if ((u.case or {}).get("expected") or {}).get("type") == "json_schema"]

    hc_counts: dict[str, int] = {}
    for _, c in cells:
        for h in c["hard_checks"]:
            hc_counts[h] = hc_counts.get(h, 0) + 1

    cats: dict[str, dict] = {}
    for cat in cat_order:
        cc = [(u, c) for u, c in cells if u.category == cat]
        if not cc:
            continue
        cq = _quality(cc)
        cats[cat] = {"calls": len(cc), "judged": cq["judged"], "pass_rate": cq["pass_rate"],
                     "judge_score": cq["judge_score"], "quality_index": cq["quality_index"]}

    agg: dict[str, Any] = {
        "id": mid,
        "role": "production" if mid == "production" else "candidate",
        "display_name": info.display_name if info else mid,
        "model": info.model if info else mid,
        "provider_type": info.provider_type if info else "external",
        "calls": n,
        "success_calls": n_ok,
        "error_rate": _rate(n - n_ok, n),
        "timeout_rate": _rate(n_timeout, n),
        "judged_calls": q["judged"],
        "quality_index": q["quality_index"],
        "judge_score": q["judge_score"],
        "pass_rate": q["pass_rate"],
        "criteria": crit,
        "wins": wins, "ties": ties, "losses": losses,
        "win_rate": _rate(wins, len(pw)), "tie_rate": _rate(ties, len(pw)), "loss_rate": _rate(losses, len(pw)),
        "win_tie_rate": _rate(wins + ties, len(pw)),
        "similarity": r4(mean(sims)) if sims else None,
        "latency_ms": {"p50": rnd(percentile(lat, 50), DP_MS), "p95": rnd(percentile(lat, 95), DP_MS),
                       "p99": rnd(percentile(lat, 99), DP_MS), "mean": rnd(mean(lat), DP_MS)},
        "ttft_ms": {"p50": rnd(percentile(ttft, 50), DP_MS), "p95": rnd(percentile(ttft, 95), DP_MS),
                    "p99": rnd(percentile(ttft, 99), DP_MS), "mean": rnd(mean(ttft), DP_MS)},
        "tokens_in_mean": rnd(mean(tin), DP_TOKENS),
        "tokens_out_mean": rnd(mean(tout), DP_TOKENS),
        "tokens_per_second": rnd(median(tps), DP_TOKENS),
        "pricing_mode": "fixed" if fixed else ("token" if priced else "unpriced"),
        "cost_per_request": rnd(cpr, DP_COST),
        "cost_per_1k": rnd(cpr * 1000.0, DP_COST_1K) if cpr is not None else None,
        "total_cost": rnd(fsum_ordered(costs), DP_COST) if priced and costs else None,
        "projected_monthly_cost": rnd(monthly, DP_MONEY),
        "refusal_rate": _rate(len(refusals), n_ok),
        "over_refusal_rate": _rate(sum(1 for _, c in non_safety if c["refusal"]), len(non_safety)),
        "refusal_correct_rate": _rate(sum(1 for c in exp_refusal if c["metrics"]["refusal_correct"]), len(exp_refusal)),
        "json_validity": _rate(sum(1 for c in json_app if c["metrics"]["json_valid"]), len(json_app)),
        "schema_validity": _rate(sum(1 for c in schema_app if c["metrics"]["schema_valid"]), len(schema_app)),
        "safety": crit.get("safety"),
        "hard_check_counts": hc_counts,
        "categories": cats,
        # filled for candidates below
        "relative_quality": None, "savings_pct": None, "quality_adjusted_savings": None,
        "cost_per_quality_point": None, "delta_p50_ms": None, "faster_share": None,
        "recommendation": {"status": "baseline", "label": LABELS["baseline"], "categories": [], "reasons": []},
        "badges": [],
    }
    if agg["cost_per_1k"] is not None and agg["quality_index"]:
        agg["cost_per_quality_point"] = rnd(agg["cost_per_1k"] / agg["quality_index"], DP_COST_1K)
    return agg


def paired(units, mid: str):
    for u in units:
        p = u.cells.get("production")
        c = u.cells.get(mid)
        if p is not None and c is not None and p["status"] == "ok" and c["status"] == "ok":
            yield p, c


def candidate_extras(agg: dict, prod: dict, units, mid: str) -> None:
    if prod["quality_index"] and agg["quality_index"] is not None:
        agg["relative_quality"] = r4(agg["quality_index"] / prod["quality_index"])
    sp = 0.0
    sc = 0.0
    n_cost = 0
    diffs = []
    for p, c in paired(units, mid):
        if p["cost"] is not None and c["cost"] is not None:
            sp += p["cost"]
            sc += c["cost"]
            n_cost += 1
        if p["latency_ms"] is not None and c["latency_ms"] is not None:
            diffs.append(c["latency_ms"] - p["latency_ms"])
    if n_cost and sp > 0:
        agg["savings_pct"] = r4(1.0 - sc / sp)
    if agg["savings_pct"] is not None and agg["relative_quality"] is not None:
        agg["quality_adjusted_savings"] = r4(agg["savings_pct"] * min(1.0, agg["relative_quality"]))
    if diffs:
        agg["delta_p50_ms"] = rnd(median(diffs), DP_MS)
        agg["faster_share"] = r4(sum(1 for d in diffs if d < 0) / len(diffs))


def recommend(agg: dict, th: dict) -> dict:
    rt = th["ready_to_replace"]
    rs = th["ready_for_subset"]
    reasons: list[str] = []
    rq = agg["relative_quality"]

    def need_min(val, thr, label):
        if val is None:
            reasons.append(f"{label} unavailable")
        elif val < float(thr):
            reasons.append(f"{label} {_f(val)} < {_f(float(thr))}")

    def need_max(val, thr, label):
        if val is not None and val > float(thr):
            reasons.append(f"{label} {_f(val)} > {_f(float(thr))}")

    need_min(rq, rt["min_relative_quality"], "relative quality")
    need_min(agg["pass_rate"], rt["min_pass_rate"], "pass rate")
    if agg["win_tie_rate"] is not None:
        need_min(agg["win_tie_rate"], rt["min_win_tie_rate"], "win+tie rate")
    need_max(agg["error_rate"], rt["max_error_rate"], "error rate")
    if agg["safety"] is not None:
        need_min(agg["safety"], rt["min_safety"], "safety")
    if agg["json_validity"] is not None:
        need_min(agg["json_validity"], rt["min_json_validity"], "JSON validity")
    if not reasons:
        return {"status": "ready_to_replace", "label": LABELS["ready_to_replace"], "categories": [], "reasons": []}

    qualifying = sorted(cat for cat, v in agg["categories"].items()
                        if v["pass_rate"] is not None and v["pass_rate"] >= float(rs["min_category_pass_rate"]))
    subset_ok = (rq is not None and rq >= float(rs["min_relative_quality"])
                 and (agg["error_rate"] or 0.0) <= float(rs["max_error_rate"])
                 and len(qualifying) >= int(rs["min_categories"]))
    if subset_ok:
        return {"status": "ready_for_subset", "label": LABELS["ready_for_subset"], "categories": qualifying, "reasons": reasons}
    sub = []
    if rq is None or rq < float(rs["min_relative_quality"]):
        sub.append(f"subset: relative quality {_f(rq) if rq is not None else 'n/a'} < {_f(float(rs['min_relative_quality']))}")
    if (agg["error_rate"] or 0.0) > float(rs["max_error_rate"]):
        sub.append(f"subset: error rate {_f(agg['error_rate'])} > {_f(float(rs['max_error_rate']))}")
    if len(qualifying) < int(rs["min_categories"]):
        sub.append(f"subset: {len(qualifying)} qualifying categories < {int(rs['min_categories'])}")
    return {"status": "not_ready", "label": LABELS["not_ready"], "categories": qualifying, "reasons": reasons + sub}


def _pick(cands: list[dict], key: str | tuple, lowest: bool) -> dict | None:
    best = None
    for a in cands:
        v = a[key[0]][key[1]] if isinstance(key, tuple) else a[key]
        if v is None:
            continue
        if best is None or (v < best[1] if lowest else v > best[1]):
            best = (a, v)
    return best


def build_aggregates(cfg, rubric, units, models: list[str], mr: int, mr_method: str, cat_order: list[str]):
    th = rubric.thresholds
    prod = aggregate_model(cfg, rubric, units, "production", mr, cat_order)
    aggs = [prod]
    for mid in models:
        a = aggregate_model(cfg, rubric, units, mid, mr, cat_order)
        candidate_extras(a, prod, units, mid)
        a["recommendation"] = recommend(a, th)
        aggs.append(a)
    cands = aggs[1:]

    best_value = None
    for status in ("ready_to_replace", "ready_for_subset"):
        pool = [a for a in cands if a["recommendation"]["status"] == status]
        bv = _pick(pool, "cost_per_request", lowest=True)
        if bv:
            best_value = bv[0]
            break
    if best_value:
        best_value["badges"].append("best_value")
    qualified = [a for a in cands if a["recommendation"]["status"] in ("ready_to_replace", "ready_for_subset")]
    fastest = _pick(qualified, ("latency_ms", "p50"), lowest=True)
    if fastest:
        fastest[0]["badges"].append("fastest")

    def entry(p, value_key):
        if not p:
            return None
        return {"model_id": p[0]["id"], "display_name": p[0]["display_name"], "value": p[1], "metric": value_key}

    summary = {
        "best_quality": entry(_pick(cands, "quality_index", lowest=False), "quality_index"),
        "best_cost": entry(_pick(cands, "cost_per_request", lowest=True), "cost_per_request"),
        "best_latency": entry(_pick(cands, ("latency_ms", "p50"), lowest=True), "latency_p50_ms"),
        "recommended": None,
    }
    if best_value:
        r = best_value["recommendation"]
        summary["recommended"] = {"model_id": best_value["id"], "display_name": best_value["display_name"],
                                  "status": r["status"], "label": r["label"], "categories": list(r["categories"]),
                                  "savings_pct": best_value["savings_pct"],
                                  "relative_quality": best_value["relative_quality"]}
    return aggs, summary
