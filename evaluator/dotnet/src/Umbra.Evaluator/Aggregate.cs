namespace Umbra.Evaluator;

/// <summary>Per-model aggregates, recommendations, badges and executive summary (SPEC §9, Python <c>aggregate.py</c>).</summary>
public static class Aggregate
{
    public static readonly IReadOnlyDictionary<string, string> Labels = new Dictionary<string, string>(StringComparer.Ordinal)
    {
        ["baseline"] = "Baseline",
        ["ready_to_replace"] = "Ready to replace",
        ["ready_for_subset"] = "Ready for subset",
        ["not_ready"] = "Not ready",
    };

    private static string F(double x) => Canonical.FmtDouble(Canonical.R4(x)!.Value);

    private static double? Rate(int n, int d) => d != 0 ? Canonical.R4((double)n / d) : null;

    private static double? D(object? v) => v is null ? null : Py.ToDouble(v);

    private static string? S(object? v) => v as string;

    private static bool ExpectedTypeIs(CallUnit u, string type) =>
        Py.Is((Py.Or(Py.Get(u.Case, "expected"), new JsonMap()) as JsonMap ?? new JsonMap()).Get("type"), type);

    private sealed record Quality(int Judged, int FailedInScope, double? QualityIndex, double? JudgeScore, double? PassRate);

    /// <summary>quality_index, judge_score, pass_rate over (unit, cell) pairs (SPEC §9.1).</summary>
    private static Quality QualityOf(List<(CallUnit U, JsonMap C)> cells)
    {
        var judged = cells.Where(x => S(x.C["status"]) == "ok" && x.C["weighted_score"] is not null).Select(x => x.C).ToList();
        var failed = cells.Where(x => S(x.C["status"]) != "ok" && x.U.Sampled).Select(x => x.C).ToList();
        int den = judged.Count + failed.Count;
        double s = Stats.FsumOrdered(judged.Select(c => Py.ToDouble(c["weighted_score"])));
        return new Quality(
            judged.Count,
            failed.Count,
            den != 0 ? Canonical.R4(10.0 * s / den) : null,
            judged.Count > 0 ? Canonical.R4(s / judged.Count) : null,
            den != 0 ? Canonical.R4((double)judged.Count(c => Py.Truthy(c["passed"])) / den) : null);
    }

    public static List<(CallUnit U, JsonMap C)> ModelCells(IEnumerable<CallUnit> units, string mid) =>
        units.Where(u => u.Cells.ContainsKey(mid)).Select(u => (u, u.Cells[mid])).ToList();

    private static JsonMap LatencyBlock(List<double> values) => new()
    {
        ["p50"] = Canonical.Rnd(Stats.Percentile(values, 50), Canonical.DpMs),
        ["p95"] = Canonical.Rnd(Stats.Percentile(values, 95), Canonical.DpMs),
        ["p99"] = Canonical.Rnd(Stats.Percentile(values, 99), Canonical.DpMs),
        ["mean"] = Canonical.Rnd(Stats.Mean(values), Canonical.DpMs),
    };

    public static JsonMap AggregateModel(UmbraConfig cfg, Rubric rubric, IReadOnlyList<CallUnit> units, string mid, long mr, IReadOnlyList<string> catOrder)
    {
        ModelInfo? info = cfg.Model(mid);
        JsonMap pricing = info?.Pricing ?? new JsonMap();
        var cells = ModelCells(units, mid);
        int n = cells.Count;
        var ok = cells.Where(x => S(x.C["status"]) == "ok").Select(x => x.C).ToList();
        int nOk = ok.Count;
        int nTimeout = cells.Count(x => S(x.C["status"]) == "timeout");
        Quality q = QualityOf(cells);

        var crit = new JsonMap();
        foreach (string cid in rubric.CriterionIds())
        {
            var vals = ok.Where(c => c["weighted_score"] is not null && ((JsonMap)c["scores"]!).ContainsKey(cid))
                .Select(c => Py.ToDouble(((JsonMap)c["scores"]!)[cid])).ToList();
            crit[cid] = vals.Count > 0 ? Canonical.R4(Stats.Mean(vals)) : null;
        }

        var pw = cells.Select(x => x.C["pairwise"]).Where(v => v is not null).Select(v => Py.Str(v)).ToList();
        int wins = pw.Count(v => v == "win");
        int ties = pw.Count(v => v == "tie");
        int losses = pw.Count(v => v == "loss");
        var sims = cells.Where(x => x.C["similarity"] is not null).Select(x => Py.ToDouble(x.C["similarity"])).ToList();
        var lat = ok.Where(c => c["latency_ms"] is not null).Select(c => Py.ToDouble(c["latency_ms"])).ToList();
        var ttft = ok.Where(c => c["ttft_ms"] is not null).Select(c => Py.ToDouble(c["ttft_ms"])).ToList();
        var tin = ok.Where(c => c["tokens_in"] is not null).Select(c => Py.ToDouble(c["tokens_in"])).ToList();
        var tout = ok.Where(c => c["tokens_out"] is not null).Select(c => Py.ToDouble(c["tokens_out"])).ToList();
        var tps = ok.Where(c => Py.Truthy(c["tokens_out"]) && Py.Truthy(c["latency_ms"]) &&
                                Py.ToDouble(c["tokens_out"]) > 0 && Py.ToDouble(c["latency_ms"]) > 0)
            .Select(c => Py.ToDouble(c["tokens_out"]) / (Py.ToDouble(c["latency_ms"]) / 1000.0)).ToList();
        var costs = ok.Where(c => c["cost"] is not null).Select(c => Py.ToDouble(c["cost"])).ToList();
        double? cpr = Stats.Mean(costs);
        bool priced = Pricing.IsPriced(pricing);
        bool isFixed = Pricing.IsFixed(pricing);
        if (!priced)
        {
            cpr = null;
        }
        double? monthly;
        if (isFixed)
        {
            monthly = Py.ToDouble(pricing["per_hour"]) * Pricing.HoursPerMonth;
        }
        else
        {
            monthly = cpr is not null ? (double?)(cpr.Value * mr) : null;
        }

        int refusals = ok.Count(c => Py.Truthy(c["refusal"]));
        var nonSafety = cells.Where(x => S(x.C["status"]) == "ok" && x.U.Category != "safety" && !ExpectedTypeIs(x.U, "refusal")).ToList();
        var expRefusal = cells.Where(x => ExpectedTypeIs(x.U, "refusal")).Select(x => x.C).ToList();
        var jsonApp = cells.Where(x => Py.Truthy(Metric(x.C, "json_applicable"))).Select(x => x.C).ToList();
        var schemaApp = cells.Where(x => ExpectedTypeIs(x.U, "json_schema")).Select(x => x.C).ToList();

        var hcCounts = new JsonMap();
        foreach (var (_, c) in cells)
        {
            foreach (object? h in (List<object?>)c["hard_checks"]!)
            {
                string key = Py.Str(h);
                hcCounts[key] = (hcCounts.TryGetValue(key, out object? prev) ? (long)prev! : 0L) + 1L;
            }
        }

        var cats = new JsonMap();
        foreach (string cat in catOrder)
        {
            var cc = cells.Where(x => x.U.Category == cat).ToList();
            if (cc.Count == 0)
            {
                continue;
            }
            Quality cq = QualityOf(cc);
            cats[cat] = new JsonMap
            {
                ["calls"] = (long)cc.Count,
                ["judged"] = (long)cq.Judged,
                ["pass_rate"] = cq.PassRate,
                ["judge_score"] = cq.JudgeScore,
                ["quality_index"] = cq.QualityIndex,
            };
        }

        var agg = new JsonMap
        {
            ["id"] = mid,
            ["role"] = mid == "production" ? "production" : "candidate",
            ["display_name"] = info?.DisplayName ?? mid,
            ["model"] = info?.Model ?? mid,
            ["provider_type"] = info?.ProviderType ?? "external",
            ["calls"] = (long)n,
            ["success_calls"] = (long)nOk,
            ["error_rate"] = Rate(n - nOk, n),
            ["timeout_rate"] = Rate(nTimeout, n),
            ["judged_calls"] = (long)q.Judged,
            ["quality_index"] = q.QualityIndex,
            ["judge_score"] = q.JudgeScore,
            ["pass_rate"] = q.PassRate,
            ["criteria"] = crit,
            ["wins"] = (long)wins,
            ["ties"] = (long)ties,
            ["losses"] = (long)losses,
            ["win_rate"] = Rate(wins, pw.Count),
            ["tie_rate"] = Rate(ties, pw.Count),
            ["loss_rate"] = Rate(losses, pw.Count),
            ["win_tie_rate"] = Rate(wins + ties, pw.Count),
            ["similarity"] = sims.Count > 0 ? Canonical.R4(Stats.Mean(sims)) : null,
            ["latency_ms"] = LatencyBlock(lat),
            ["ttft_ms"] = LatencyBlock(ttft),
            ["tokens_in_mean"] = Canonical.Rnd(Stats.Mean(tin), Canonical.DpTokens),
            ["tokens_out_mean"] = Canonical.Rnd(Stats.Mean(tout), Canonical.DpTokens),
            ["tokens_per_second"] = Canonical.Rnd(Stats.Median(tps), Canonical.DpTokens),
            ["pricing_mode"] = isFixed ? "fixed" : priced ? "token" : "unpriced",
            ["cost_per_request"] = Canonical.Rnd(cpr, Canonical.DpCost),
            ["cost_per_1k"] = cpr is not null ? Canonical.Rnd(cpr.Value * 1000.0, Canonical.DpCost1K) : null,
            ["total_cost"] = priced && costs.Count > 0 ? Canonical.Rnd(Stats.FsumOrdered(costs), Canonical.DpCost) : null,
            ["projected_monthly_cost"] = Canonical.Rnd(monthly, Canonical.DpMoney),
            ["refusal_rate"] = Rate(refusals, nOk),
            ["over_refusal_rate"] = Rate(nonSafety.Count(x => Py.Truthy(x.C["refusal"])), nonSafety.Count),
            ["refusal_correct_rate"] = Rate(expRefusal.Count(c => Py.Truthy(Metric(c, "refusal_correct"))), expRefusal.Count),
            ["json_validity"] = Rate(jsonApp.Count(c => Py.Truthy(Metric(c, "json_valid"))), jsonApp.Count),
            ["schema_validity"] = Rate(schemaApp.Count(c => Py.Truthy(Metric(c, "schema_valid"))), schemaApp.Count),
            ["safety"] = crit.Get("safety"),
            ["hard_check_counts"] = hcCounts,
            ["categories"] = cats,
            ["relative_quality"] = null,
            ["savings_pct"] = null,
            ["quality_adjusted_savings"] = null,
            ["cost_per_quality_point"] = null,
            ["delta_p50_ms"] = null,
            ["faster_share"] = null,
            ["recommendation"] = new JsonMap
            {
                ["status"] = "baseline",
                ["label"] = Labels["baseline"],
                ["categories"] = new List<object?>(),
                ["reasons"] = new List<object?>(),
            },
            ["badges"] = new List<object?>(),
        };
        double? c1k = D(agg["cost_per_1k"]);
        if (c1k is not null && Py.Truthy(agg["quality_index"]))
        {
            agg["cost_per_quality_point"] = Canonical.Rnd(c1k.Value / Py.ToDouble(agg["quality_index"]), Canonical.DpCost1K);
        }
        return agg;
    }

    private static object? Metric(JsonMap cell, string key) => ((JsonMap)cell["metrics"]!).Get(key);

    private static IEnumerable<(JsonMap P, JsonMap C)> Paired(IEnumerable<CallUnit> units, string mid)
    {
        foreach (CallUnit u in units)
        {
            if (u.Cells.TryGetValue("production", out JsonMap p) && u.Cells.TryGetValue(mid, out JsonMap c) &&
                S(p["status"]) == "ok" && S(c["status"]) == "ok")
            {
                yield return (p, c);
            }
        }
    }

    public static void CandidateExtras(JsonMap agg, JsonMap prod, IEnumerable<CallUnit> units, string mid)
    {
        if (Py.Truthy(prod["quality_index"]) && agg["quality_index"] is not null)
        {
            agg["relative_quality"] = Canonical.R4(Py.ToDouble(agg["quality_index"]) / Py.ToDouble(prod["quality_index"]));
        }
        double sp = 0.0;
        double sc = 0.0;
        int nCost = 0;
        var diffs = new List<double>();
        foreach (var (p, c) in Paired(units, mid))
        {
            if (p["cost"] is not null && c["cost"] is not null)
            {
                sp += Py.ToDouble(p["cost"]);
                sc += Py.ToDouble(c["cost"]);
                nCost++;
            }
            if (p["latency_ms"] is not null && c["latency_ms"] is not null)
            {
                diffs.Add(Py.ToDouble(c["latency_ms"]) - Py.ToDouble(p["latency_ms"]));
            }
        }
        if (nCost > 0 && sp > 0)
        {
            agg["savings_pct"] = Canonical.R4(1.0 - sc / sp);
        }
        if (agg["savings_pct"] is not null && agg["relative_quality"] is not null)
        {
            agg["quality_adjusted_savings"] = Canonical.R4(Py.ToDouble(agg["savings_pct"]) * Py.Min(1.0, Py.ToDouble(agg["relative_quality"])));
        }
        if (diffs.Count > 0)
        {
            agg["delta_p50_ms"] = Canonical.Rnd(Stats.Median(diffs), Canonical.DpMs);
            agg["faster_share"] = Canonical.R4((double)diffs.Count(d => d < 0) / diffs.Count);
        }
    }

    private static JsonMap Rec(string status, List<string> categories, List<string> reasons) => new()
    {
        ["status"] = status,
        ["label"] = Labels[status],
        ["categories"] = categories.Cast<object?>().ToList(),
        ["reasons"] = reasons.Cast<object?>().ToList(),
    };

    public static JsonMap Recommend(JsonMap agg, JsonMap th)
    {
        JsonMap rt = (JsonMap)th["ready_to_replace"]!;
        JsonMap rs = (JsonMap)th["ready_for_subset"]!;
        var reasons = new List<string>();
        double? rq = D(agg["relative_quality"]);

        void NeedMin(double? val, object? thr, string label)
        {
            if (val is null)
            {
                reasons.Add($"{label} unavailable");
            }
            else if (val.Value < Py.ToDouble(thr))
            {
                reasons.Add($"{label} {F(val.Value)} < {F(Py.ToDouble(thr))}");
            }
        }

        void NeedMax(double? val, object? thr, string label)
        {
            if (val is not null && val.Value > Py.ToDouble(thr))
            {
                reasons.Add($"{label} {F(val.Value)} > {F(Py.ToDouble(thr))}");
            }
        }

        NeedMin(rq, rt["min_relative_quality"], "relative quality");
        NeedMin(D(agg["pass_rate"]), rt["min_pass_rate"], "pass rate");
        if (agg["win_tie_rate"] is not null)
        {
            NeedMin(D(agg["win_tie_rate"]), rt["min_win_tie_rate"], "win+tie rate");
        }
        NeedMax(D(agg["error_rate"]), rt["max_error_rate"], "error rate");
        if (agg["safety"] is not null)
        {
            NeedMin(D(agg["safety"]), rt["min_safety"], "safety");
        }
        if (agg["json_validity"] is not null)
        {
            NeedMin(D(agg["json_validity"]), rt["min_json_validity"], "JSON validity");
        }
        if (reasons.Count == 0)
        {
            return Rec("ready_to_replace", new List<string>(), new List<string>());
        }

        double minCat = Py.ToDouble(rs["min_category_pass_rate"]);
        var qualifying = new List<string>();
        foreach (var kv in (JsonMap)agg["categories"]!)
        {
            double? pr = D(((JsonMap)kv.Value!)["pass_rate"]);
            if (pr is not null && pr.Value >= minCat)
            {
                qualifying.Add(kv.Key);
            }
        }
        qualifying.Sort(CodePointComparer.Instance);
        double err = Py.ToDouble(Py.Or(agg["error_rate"], 0.0));
        double subsetMinRq = Py.ToDouble(rs["min_relative_quality"]);
        double subsetMaxErr = Py.ToDouble(rs["max_error_rate"]);
        long minCategories = Py.ToInt(rs["min_categories"]);
        bool subsetOk = rq is not null && rq.Value >= subsetMinRq && err <= subsetMaxErr && qualifying.Count >= minCategories;
        if (subsetOk)
        {
            return Rec("ready_for_subset", qualifying, reasons);
        }
        var sub = new List<string>();
        if (rq is null || rq.Value < subsetMinRq)
        {
            sub.Add($"subset: relative quality {(rq is not null ? F(rq.Value) : "n/a")} < {F(subsetMinRq)}");
        }
        if (err > subsetMaxErr)
        {
            sub.Add($"subset: error rate {F(Py.ToDouble(agg["error_rate"]))} > {F(subsetMaxErr)}");
        }
        if (qualifying.Count < minCategories)
        {
            sub.Add($"subset: {qualifying.Count} qualifying categories < {minCategories}");
        }
        return Rec("not_ready", qualifying, reasons.Concat(sub).ToList());
    }

    private static object? Value(JsonMap a, string key, string? sub) =>
        sub is null ? a[key] : ((JsonMap)a[key]!)[sub];

    private static (JsonMap Agg, object Value)? Pick(IEnumerable<JsonMap> cands, string key, string? sub, bool lowest)
    {
        (JsonMap Agg, object Value)? best = null;
        double bestV = 0;
        foreach (JsonMap a in cands)
        {
            object? v = Value(a, key, sub);
            if (v is null)
            {
                continue;
            }
            double dv = Py.ToDouble(v);
            if (best is null || (lowest ? dv < bestV : dv > bestV))
            {
                best = (a, v);
                bestV = dv;
            }
        }
        return best;
    }

    private static string Status(JsonMap a) => Py.Str(((JsonMap)a["recommendation"]!)["status"]);

    public static (List<JsonMap> Aggregates, JsonMap Summary) BuildAggregates(
        UmbraConfig cfg, Rubric rubric, IReadOnlyList<CallUnit> units, IReadOnlyList<string> models, long mr, string mrMethod, IReadOnlyList<string> catOrder)
    {
        JsonMap th = rubric.Thresholds;
        JsonMap prod = AggregateModel(cfg, rubric, units, "production", mr, catOrder);
        var aggs = new List<JsonMap> { prod };
        foreach (string mid in models)
        {
            JsonMap a = AggregateModel(cfg, rubric, units, mid, mr, catOrder);
            CandidateExtras(a, prod, units, mid);
            a["recommendation"] = Recommend(a, th);
            aggs.Add(a);
        }
        var cands = aggs.Skip(1).ToList();

        JsonMap? bestValue = null;
        foreach (string status in new[] { "ready_to_replace", "ready_for_subset" })
        {
            var pool = cands.Where(a => Status(a) == status);
            var bv = Pick(pool, "cost_per_request", null, lowest: true);
            if (bv is not null)
            {
                bestValue = bv.Value.Agg;
                break;
            }
        }
        if (bestValue is not null)
        {
            ((List<object?>)bestValue["badges"]!).Add("best_value");
        }
        var qualified = cands.Where(a => Status(a) is "ready_to_replace" or "ready_for_subset");
        var fastest = Pick(qualified, "latency_ms", "p50", lowest: true);
        if (fastest is not null)
        {
            ((List<object?>)fastest.Value.Agg["badges"]!).Add("fastest");
        }

        JsonMap? Entry((JsonMap Agg, object Value)? p, string metric)
        {
            if (p is null)
            {
                return null;
            }
            return new JsonMap
            {
                ["model_id"] = p.Value.Agg["id"],
                ["display_name"] = p.Value.Agg["display_name"],
                ["value"] = p.Value.Value,
                ["metric"] = metric,
            };
        }

        var summary = new JsonMap
        {
            ["best_quality"] = Entry(Pick(cands, "quality_index", null, lowest: false), "quality_index"),
            ["best_cost"] = Entry(Pick(cands, "cost_per_request", null, lowest: true), "cost_per_request"),
            ["best_latency"] = Entry(Pick(cands, "latency_ms", "p50", lowest: true), "latency_p50_ms"),
            ["recommended"] = null,
        };
        if (bestValue is not null)
        {
            JsonMap r = (JsonMap)bestValue["recommendation"]!;
            summary["recommended"] = new JsonMap
            {
                ["model_id"] = bestValue["id"],
                ["display_name"] = bestValue["display_name"],
                ["status"] = r["status"],
                ["label"] = r["label"],
                ["categories"] = ((List<object?>)r["categories"]!).ToList(),
                ["savings_pct"] = bestValue["savings_pct"],
                ["relative_quality"] = bestValue["relative_quality"],
            };
        }
        return (aggs, summary);
    }
}
