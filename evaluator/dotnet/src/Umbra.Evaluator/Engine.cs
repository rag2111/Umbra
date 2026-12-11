using System.Globalization;
using System.Text.RegularExpressions;

namespace Umbra.Evaluator;

/// <summary>Options of one evaluation run (Python <c>RunOptions</c>).</summary>
public sealed class RunOptions
{
    public required string Input { get; init; }
    public required string Out { get; init; }
    public string? Rubric { get; init; }
    public string? RunId { get; init; }
    public string? Dataset { get; init; }
    public bool MockJudge { get; init; }
    public int? Workers { get; init; }
    public int? Limit { get; init; }
    public bool Rejudge { get; init; }
    public long? MonthlyRequests { get; init; }
    public List<string> Plugins { get; init; } = new();
    /// <summary>Accepted for CLI parity with Python (<c>--no-entry-points</c>); .NET has no entry-point discovery.</summary>
    public bool EntryPoints { get; init; } = true;
    /// <summary>Plugin instances registered in code (in addition to <see cref="Plugins"/> specs).</summary>
    public List<IUmbraMetric> PluginInstances { get; init; } = new();
    /// <summary>Overrides the <c>UMBRA_FIXED_NOW</c> environment variable when set (tests).</summary>
    public string? FixedNow { get; init; }
    public Action<string> Log { get; init; } = s => Console.Error.WriteLine(s);
}

/// <summary>One production call with its cells (Python <c>CallUnit</c>).</summary>
public sealed class CallUnit
{
    public required string CaseId { get; init; }
    public required string CorrelationId { get; init; }
    public required CallGroup Group { get; init; }
    public JsonMap? Request { get; init; }
    public JsonMap? Case { get; init; }
    public required string Category { get; init; }
    public long SortRep { get; init; }
    public string SortTimestamp { get; init; } = "";
    public int Repetition { get; set; }
    public OrderedMap<JsonMap> Cells { get; } = new();
    public OrderedMap<CellInput> Inputs { get; } = new();
    public bool Sampled { get; set; } = true;
}

/// <summary>Evaluation pipeline: captures → cells → judge → aggregates → results document (SPEC §3–10).</summary>
public sealed class Engine
{
    public const string SchemaId = "umbra-results/v1";
    public const string ToolName = "umbra-evaluator";
    public const string ToolLanguage = "dotnet";
    public const string ToolVersion = "1.0.0";
    public const string DefaultDataset = "datasets/contoso-customer-support/cases.jsonl";
    public const int PromptLimit = 2000;
    public const int AnswerLimit = 4000;

    private readonly UmbraConfig _cfg;
    private readonly RunOptions _opts;
    private readonly Rubric _rubric;
    private readonly bool _mock;
    private readonly JudgeSettings _js;
    private readonly List<string> _warnings = new();
    private readonly List<IUmbraMetric> _plugins;
    private readonly LlmJudge? _llm;
    private string _simMethod = Similarity.MethodHash;
    private int _judgeErrors;

    public Engine(UmbraConfig cfg, RunOptions opts)
    {
        _cfg = cfg;
        _opts = opts;
        string rubricPath = Py.Str(Py.Or(opts.Rubric, cfg.Judge.Get("rubric"), "config/rubrics/default.yaml"));
        _rubric = ConfigLoader.LoadRubric(cfg.Resolve(rubricPath));
        _mock = opts.MockJudge || Py.Str(Py.Or(cfg.Judge.Get("type"), "")) == "mock";
        _js = JudgeSettings.From(cfg.Judge, _rubric, Py.Or(cfg.Raw.Get("production"), new JsonMap()) as JsonMap ?? new JsonMap(), _mock);
        var specs = new List<string>(opts.Plugins);
        specs.AddRange(_rubric.Plugins);
        _plugins = PluginLoader.LoadPlugins(specs, opts.PluginInstances);
        if (!_mock)
        {
            var cache = new JudgeCache(Path.Combine(opts.Out, "judge-cache.jsonl"), opts.Rejudge);
            _llm = new LlmJudge(_js, cache, Py.Strip(Py.Str(_rubric.Prompts.Get("system"))));
            if (_js.EmbeddingsDeployment is not null)
            {
                _simMethod = "embedding:" + _js.EmbeddingsDeployment;
            }
        }
    }

    public Rubric Rubric => _rubric;

    public IReadOnlyList<IUmbraMetric> Plugins => _plugins;

    // ------------------------------------------------------------------ time
    private string? FixedNow()
    {
        string? f = _opts.FixedNow ?? Environment.GetEnvironmentVariable("UMBRA_FIXED_NOW");
        return string.IsNullOrEmpty(f) ? null : f;
    }

    public static string NowIso(string? fixedNow)
    {
        if (!string.IsNullOrEmpty(fixedNow))
        {
            return fixedNow;
        }
        return DateTime.UtcNow.ToString("yyyy'-'MM'-'dd'T'HH':'mm':'ss'Z'", CultureInfo.InvariantCulture);
    }

    private static readonly Regex IsoRe = new(
        @"^([0-9]{4})-([0-9]{2})-([0-9]{2})(?:.([0-9]{2})(?::?([0-9]{2})(?::?([0-9]{2})(?:[.,]([0-9]+))?)?)?)?" +
        @"(Z|z|[+-][0-9]{2}(?::?[0-9]{2}(?::?[0-9]{2}(?:[.,][0-9]+)?)?)?)?$",
        RegexOptions.CultureInvariant | RegexOptions.Singleline);

    /// <summary>ISO-8601 timestamp to integer epoch milliseconds (Z/naive = UTC, sub-ms truncated), or null.</summary>
    public static long? ParseTsMs(string? ts)
    {
        if (string.IsNullOrEmpty(ts))
        {
            return null;
        }
        Match m = IsoRe.Match(Py.Strip(ts));
        if (!m.Success)
        {
            return null;
        }
        int Grp(int i) => m.Groups[i].Success ? int.Parse(m.Groups[i].Value, CultureInfo.InvariantCulture) : 0;
        int year = Grp(1);
        int month = Grp(2);
        int day = Grp(3);
        int hour = Grp(4);
        int minute = Grp(5);
        int second = Grp(6);
        if (year < 1 || month < 1 || month > 12 || day < 1 || day > DateTime.DaysInMonth(year, month) ||
            hour > 23 || minute > 59 || second > 59)
        {
            return null;
        }
        long micro = 0;
        if (m.Groups[7].Success)
        {
            string frac = (m.Groups[7].Value + "000000").Substring(0, 6);
            micro = long.Parse(frac, CultureInfo.InvariantCulture);
        }
        long offsetSeconds = 0;
        string tz = m.Groups[8].Success ? m.Groups[8].Value : "";
        if (tz.Length > 0 && tz != "Z" && tz != "z")
        {
            int sign = tz[0] == '-' ? -1 : 1;
            string digits = tz.Substring(1).Replace(":", "");
            int dot = digits.IndexOfAny(new[] { '.', ',' });
            string whole = dot >= 0 ? digits.Substring(0, dot) : digits;
            int oh = int.Parse(whole.Substring(0, 2), CultureInfo.InvariantCulture);
            int om = whole.Length >= 4 ? int.Parse(whole.Substring(2, 2), CultureInfo.InvariantCulture) : 0;
            int os = whole.Length >= 6 ? int.Parse(whole.Substring(4, 2), CultureInfo.InvariantCulture) : 0;
            if (oh > 23 || om > 59 || os > 59)
            {
                return null;
            }
            offsetSeconds = sign * (oh * 3600L + om * 60L + os);
        }
        long days = (long)(new DateTime(year, month, day, 0, 0, 0, DateTimeKind.Utc) - DateTime.UnixEpoch).TotalDays;
        long totalMicro = ((days * 86400L + hour * 3600L + minute * 60L + second) - offsetSeconds) * 1_000_000L + micro;
        long ms = totalMicro / 1000L;
        if (totalMicro % 1000L < 0)
        {
            ms--;
        }
        return ms;
    }

    public static string DefaultRunId(string? fixedNow)
    {
        if (!string.IsNullOrEmpty(fixedNow))
        {
            long? ms = ParseTsMs(fixedNow);
            if (ms is not null)
            {
                return "run-" + DateTime.UnixEpoch.AddMilliseconds(ms.Value).ToString("yyyyMMdd'-'HHmmss", CultureInfo.InvariantCulture);
            }
        }
        return "run-" + DateTime.UtcNow.ToString("yyyyMMdd'-'HHmmss", CultureInfo.InvariantCulture);
    }

    /// <summary><c>run-yyyyMMdd-HHmmss</c> from <c>UMBRA_FIXED_NOW</c> (when set) or now.</summary>
    public static string DefaultRunId() => DefaultRunId(Environment.GetEnvironmentVariable("UMBRA_FIXED_NOW"));

    // ------------------------------------------------------------------ dataset / volume
    private (OrderedMap<JsonMap> Dataset, string? Name, List<string> Order) ResolveDataset(ICollection<string> caseIds)
    {
        if (!string.IsNullOrEmpty(_opts.Dataset))
        {
            string p = _cfg.Resolve(_opts.Dataset);
            OrderedMap<JsonMap> ds = Evaluator.Dataset.Load(p);
            return (ds, DatasetName(p), ds.Keys.ToList());
        }
        string dp = _cfg.Resolve(DefaultDataset);
        if (caseIds.Count > 0 && (File.Exists(dp) || Directory.Exists(dp)))
        {
            OrderedMap<JsonMap> ds = Evaluator.Dataset.Load(dp);
            if (caseIds.Any(ds.ContainsKey))
            {
                return (ds, DatasetName(dp), ds.Keys.ToList());
            }
        }
        return (new OrderedMap<JsonMap>(), null, new List<string>());
    }

    private static string DatasetName(string p)
    {
        string name = Path.GetFileName(p);
        if (name is "cases.jsonl" or "dataset.jsonl")
        {
            return Path.GetFileName(Path.GetDirectoryName(Path.GetFullPath(p)) ?? "");
        }
        return PathStem(name);
    }

    /// <summary>Python <c>PurePath.stem</c>.</summary>
    private static string PathStem(string name)
    {
        string suffix = Loader.Suffix(name);
        return suffix.Length > 0 ? name.Substring(0, name.Length - suffix.Length) : name;
    }

    private (long Value, string Method, string? Warning) MonthlyRequests(List<CallUnit> units, int nCases)
    {
        if (_opts.MonthlyRequests is long cli && cli != 0)
        {
            return (cli, "cli", null);
        }
        object? mr = Py.GetOr(_cfg.Evaluation, "monthly_requests", "auto");
        if (Py.IsNumber(mr) && Py.ToDouble(mr) > 0)
        {
            return (Py.ToInt(mr), "config", null);
        }
        var stamps = units.Where(u => u.Group.Production is not null)
            .Select(u => ParseTsMs(u.Group.Production!.Timestamp))
            .Where(s => s is not null).Select(s => s!.Value).ToList();
        if (stamps.Count >= 2)
        {
            double windowH = (stamps.Max() - stamps.Min()) / 3600000.0;
            if (windowH >= 1.0)
            {
                long v = (long)Canonical.Rnd(units.Count * 720.0 / windowH, 0)!.Value;
                return (Math.Max(1, v), "auto", null);
            }
        }
        long fb = Math.Max(1, nCases * 1000L);
        return (fb, "fallback",
            $"monthly_requests: capture window shorter than 1 hour; projected volume falls back to dataset size x 1000 = {fb}. " +
            "Set --monthly-requests or evaluation.monthly_requests.");
    }

    private static string StatusOf(Capture c) => c.Ok ? "ok" : c.Timeout ? "timeout" : "error";

    // ------------------------------------------------------------------ loading
    public (List<CallUnit> Units, OrderedMap<JsonMap> Dataset, string? DatasetName) LoadUnits()
    {
        var (groups, ignored) = Loader.GroupCaptures(Loader.IterRaw(_opts.Input));
        if (ignored > 0)
        {
            _warnings.Add($"{ignored} input records ignored (unknown schema, judge traces or missing correlation id).");
        }
        int noProd = groups.Values.Count(g => g.Production is null);
        if (noProd > 0)
        {
            _warnings.Add($"{noProd} correlations without a production record were skipped.");
        }
        var groupsOk = groups.Values.Where(g => g.Production is not null).ToList();
        var caseIds = new HashSet<string>(groupsOk.Select(g => g.CaseId).Where(c => c.Length > 0), StringComparer.Ordinal);
        var (dataset, dsName, dsOrder) = ResolveDataset(caseIds);
        var dsIndex = new Dictionary<string, int>(StringComparer.Ordinal);
        for (int i = 0; i < dsOrder.Count; i++)
        {
            dsIndex[dsOrder[i]] = i;
        }
        int unknown = caseIds.Count(cid => !dataset.ContainsKey(cid));
        if (dataset.Count > 0 && unknown > 0)
        {
            _warnings.Add($"{unknown} case ids not found in the dataset (category 'uncategorized').");
        }
        var units = new List<CallUnit>();
        foreach (CallGroup g in groupsOk)
        {
            Capture p = g.Production!;
            string gcid = g.CaseId;
            JsonMap? kase = gcid.Length > 0 && dataset.TryGetValue(gcid, out JsonMap found) ? found : null;
            JsonMap? req = p.Request;
            if (kase is not null && (req is null || p.RequestTruncated))
            {
                req = Evaluator.Dataset.RequestFromCase(kase);
            }
            string cid;
            string category;
            if (gcid.Length > 0)
            {
                cid = gcid;
                category = Py.Truthy(kase) ? Py.Str(Py.Or(kase!.Get("category"), "uncategorized")) : "uncategorized";
            }
            else
            {
                cid = Loader.OrganicCaseId(req, g.CorrelationId);
                category = "organic";
            }
            units.Add(new CallUnit
            {
                CaseId = cid,
                CorrelationId = g.CorrelationId,
                Group = g,
                Request = req,
                Case = kase,
                Category = category,
                SortRep = p.Repetition ?? 2147483647L,
                SortTimestamp = p.Timestamp,
            });
        }
        int big = dsIndex.Count + 1;
        units = units
            .OrderBy(u => dsIndex.TryGetValue(u.CaseId, out int ix) ? ix : big)
            .ThenBy(u => u.CaseId, CodePointComparer.Instance)
            .ThenBy(u => u.SortRep)
            .ThenBy(u => u.SortTimestamp, CodePointComparer.Instance)
            .ThenBy(u => u.CorrelationId, CodePointComparer.Instance)
            .ToList();
        var caseOrder = new List<string>();
        foreach (CallUnit u in units)
        {
            if (caseOrder.Count == 0 || caseOrder[^1] != u.CaseId)
            {
                caseOrder.Add(u.CaseId);
            }
        }
        if (_opts.Limit is int limit && limit != 0)
        {
            int take = limit > 0 ? Math.Min(limit, caseOrder.Count) : Math.Max(0, caseOrder.Count + limit);
            var keep = new HashSet<string>(caseOrder.Take(take), StringComparer.Ordinal);
            units = units.Where(u => keep.Contains(u.CaseId)).ToList();
        }
        var repCounter = new Dictionary<string, int>(StringComparer.Ordinal);
        double sampleRate = Py.ToDouble(Py.GetOr(_rubric.Judge, "sample_rate", 1.0));
        foreach (CallUnit u in units)
        {
            u.Repetition = repCounter.TryGetValue(u.CaseId, out int r) ? r : 0;
            repCounter[u.CaseId] = u.Repetition + 1;
            u.Sampled = Judge.Sampled(u.CaseId, sampleRate);
        }
        return (units, dataset, dsName);
    }

    public List<string> ModelOrder(List<CallUnit> units)
    {
        var seen = new HashSet<string>(units.SelectMany(u => u.Group.Candidates.Keys), StringComparer.Ordinal);
        var order = new List<string>();
        foreach (ModelInfo c in _cfg.Candidates)
        {
            if (seen.Contains(c.Id))
            {
                order.Add(c.Id);
            }
            else if (c.Enabled)
            {
                _warnings.Add($"Candidate '{c.Id}' is configured but has no captures.");
            }
        }
        var extra = seen.Where(mid => _cfg.Model(mid) is null).ToList();
        extra.Sort(CodePointComparer.Instance);
        if (extra.Count > 0)
        {
            _warnings.Add("Captures for candidates not in the config (unpriced, shown by id): " + string.Join(", ", extra) + ".");
        }
        order.AddRange(extra);
        return order;
    }

    // ------------------------------------------------------------------ cells
    private static CellInput InputFor(CallUnit u, Capture c, Capture? prod, CellInput? prodIn)
    {
        JsonMap kase = u.Case ?? new JsonMap();
        var context = new List<string>();
        if (Py.Or(kase.Get("context"), new List<object?>()) is List<object?> ctx)
        {
            context.AddRange(ctx.Select(Py.Str));
        }
        return new CellInput
        {
            Ok = c.Ok,
            Answer = TextUtil.StripThink(c.Content),
            ToolCalls = c.ToolCalls,
            FinishReason = c.FinishReason,
            CompletionTokens = c.CompletionTokens,
            TotalMs = c.TotalMs,
            Expected = kase.Get("expected") as JsonMap,
            Request = u.Request,
            Context = context,
            Category = u.Category,
            Role = c.Role,
            ProdOk = prod is not null && prod.Ok && prodIn is not null,
            ProdAnswer = prodIn?.Answer ?? "",
            ProdToolCalls = prodIn?.ToolCalls ?? Array.Empty<ToolCall>(),
            ProdCompletionTokens = prod?.CompletionTokens,
        };
    }

    private JsonMap Cell(Capture c, CellInput inp, string modelId, long mr)
    {
        CellMetrics res = Metrics.Compute(inp, _rubric.HardChecks);
        ModelInfo? info = _cfg.Model(modelId);
        double? cost = c.Ok ? Pricing.CallCost(info?.Pricing, c.PromptTokens, c.CachedTokens, c.CompletionTokens, mr) : null;
        return new JsonMap
        {
            ["status"] = StatusOf(c),
            ["http_status"] = c.Status,
            ["error"] = !c.Ok ? Canonical.Truncate(c.Error, 500) : null,
            ["answer"] = c.Ok ? Canonical.Truncate(inp.Answer, AnswerLimit) : null,
            ["tool_calls"] = c.Ok ? c.ToolCalls.Select(t => (object?)t.ToJson()).ToList() : new List<object?>(),
            ["finish_reason"] = c.FinishReason,
            ["latency_ms"] = Canonical.Rnd(c.TotalMs, Canonical.DpMs),
            ["ttft_ms"] = Canonical.Rnd(c.TtftMs, Canonical.DpMs),
            ["tokens_in"] = c.PromptTokens,
            ["tokens_out"] = c.CompletionTokens,
            ["tokens_cached"] = c.CachedTokens,
            ["cost"] = Canonical.Rnd(cost, Canonical.DpCost),
            ["scores"] = new JsonMap(),
            ["weighted_score"] = null,
            ["rationale"] = new JsonMap(),
            ["judge_summary"] = null,
            ["judged"] = false,
            ["judge_error"] = null,
            ["pairwise"] = null,
            ["pairwise_reason"] = null,
            ["similarity"] = null,
            ["hard_checks"] = res.HardChecks.Cast<object?>().ToList(),
            ["passed"] = !c.Ok ? (bool?)false : null,
            ["refusal"] = res.Refusal,
            ["json_valid"] = res.JsonValid,
            ["metrics"] = res.Metrics,
        };
    }

    public void BuildCells(List<CallUnit> units, List<string> models, long mr)
    {
        foreach (CallUnit u in units)
        {
            CallGroup g = u.Group;
            Capture p = g.Production!;
            CellInput pin = InputFor(u, p, null, null);
            u.Inputs["production"] = pin;
            u.Cells["production"] = Cell(p, pin, "production", mr);
            foreach (string mid in models)
            {
                if (!g.Candidates.TryGetValue(mid, out Capture c))
                {
                    continue;
                }
                CellInput inp = InputFor(u, c, p, pin);
                u.Inputs[mid] = inp;
                u.Cells[mid] = Cell(c, inp, mid, mr);
            }
        }
    }

    // ------------------------------------------------------------------ similarity
    public void ComputeSimilarity(List<CallUnit> units)
    {
        var pairs = new List<(CallUnit U, string Mid, string A, string B)>();
        foreach (CallUnit u in units)
        {
            CellInput pin = u.Inputs["production"];
            if (!pin.Ok)
            {
                continue;
            }
            string ptext = TextUtil.ComparableText(pin.Answer, pin.ToolCalls);
            foreach (var kv in u.Inputs)
            {
                if (kv.Key != "production" && kv.Value.Ok)
                {
                    pairs.Add((u, kv.Key, ptext, TextUtil.ComparableText(kv.Value.Answer, kv.Value.ToolCalls)));
                }
            }
        }
        List<double>? values = null;
        if (_llm is not null && _js.EmbeddingsDeployment is not null)
        {
            try
            {
                values = new List<double>();
                foreach (var (_, _, a, b) in pairs)
                {
                    List<List<double>> v = _llm.Embed(new[] { a, b });
                    values.Add(Similarity.CosineFloat(v[0], v[1]));
                }
            }
            catch (Exception e)
            {
                _warnings.Add($"Embeddings failed ({e.Message}); fell back to {Similarity.MethodHash}.");
                _simMethod = Similarity.MethodHash;
                values = null;
            }
        }
        values ??= pairs.Select(p => Similarity.HashSimilarity(p.A, p.B)).ToList();
        for (int i = 0; i < pairs.Count; i++)
        {
            pairs[i].U.Cells[pairs[i].Mid]["similarity"] = Canonical.R4(values[i]);
        }
    }

    // ------------------------------------------------------------------ judging
    private OrderedMap<double> WeightsFor(CallUnit u) =>
        _rubric.WeightsFor(u.Category, Py.Get(u.Case, "rubric_overrides") as JsonMap);

    private List<TResult> Map<TTask, TResult>(Func<TTask, TResult> fn, List<TTask> tasks, int workers)
    {
        if (_mock || workers <= 1 || tasks.Count <= 1)
        {
            return tasks.Select(fn).ToList();
        }
        var results = new TResult[tasks.Count];
        try
        {
            Parallel.For(0, tasks.Count, new ParallelOptions { MaxDegreeOfParallelism = workers }, i => results[i] = fn(tasks[i]));
        }
        catch (AggregateException ae) when (ae.InnerExceptions.Count > 0)
        {
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(ae.InnerExceptions[0]).Throw();
        }
        return results.ToList();
    }

    public void RunJudge(List<CallUnit> units, List<string> models)
    {
        List<string> order = _rubric.CriterionIds();
        var tasks = new List<(CallUnit U, string Mid)>();
        foreach (CallUnit u in units)
        {
            if (!u.Sampled)
            {
                continue;
            }
            foreach (string mid in new[] { "production" }.Concat(models))
            {
                if (u.Cells.ContainsKey(mid) && u.Inputs[mid].Ok)
                {
                    tasks.Add((u, mid));
                }
            }
        }
        int workers = Math.Max(1, (int)Py.ToInt(Py.Or(_opts.Workers is int wk && wk != 0 ? (int?)wk : null, _cfg.Judge.Get("workers"),
            _rubric.Judge.Get("max_workers"), 4L)));

        (PointResult? Res, string? Err) RunPoint((CallUnit U, string Mid) t)
        {
            var (u, mid) = t;
            CellInput inp = u.Inputs[mid];
            OrderedMap<double> w = WeightsFor(u);
            JsonMap cell = u.Cells[mid];
            if (_mock)
            {
                double simRef;
                if (Py.Truthy(inp.Expected))
                {
                    simRef = Py.ToDouble(Py.Or(((JsonMap)cell["metrics"]!)["similarity_expected"], 0.0));
                }
                else if (mid != "production" && cell["similarity"] is not null)
                {
                    simRef = Py.ToDouble(cell["similarity"]);
                }
                else
                {
                    simRef = 1.0;
                }
                return (Judge.MockPointwise(inp, (JsonMap)cell["metrics"]!, simRef, w, order), null);
            }
            string? reference = null;
            if (mid != "production" && u.Inputs["production"].Ok)
            {
                CellInput pi = u.Inputs["production"];
                string rt = TextUtil.ComparableText(pi.Answer, pi.ToolCalls);
                reference = rt.Length > 0 ? rt : "(empty answer)";
            }
            string prompt = Judge.PointwisePrompt(_rubric, inp, w, reference);
            string text;
            try
            {
                text = _llm!.Complete(prompt);
            }
            catch (Exception e)
            {
                return (null, $"judge call failed: {e.Message}");
            }
            PointResult? parsed = Judge.ParsePointwise(text, w);
            if (parsed is null)
            {
                return (null, "judge returned unparseable output");
            }
            return (parsed, null);
        }

        var results = Map<(CallUnit U, string Mid), (PointResult? Res, string? Err)>(RunPoint, tasks, workers);
        for (int i = 0; i < tasks.Count; i++)
        {
            ApplyPoint(tasks[i].U, tasks[i].Mid, results[i].Res, results[i].Err, order);
        }

        if (!Py.Truthy(Py.GetOr(_rubric.Judge, "pairwise", true)))
        {
            return;
        }
        var ptasks = new List<(CallUnit U, string Mid)>();
        foreach (CallUnit u in units)
        {
            if (!u.Sampled)
            {
                continue;
            }
            foreach (string mid in models)
            {
                if (u.Cells.ContainsKey(mid) && u.Inputs["production"].Ok)
                {
                    ptasks.Add((u, mid));
                }
            }
        }
        bool bias = Py.Truthy(Py.GetOr(_rubric.Judge, "position_bias_mitigation", true));
        double margin = Py.ToDouble(Py.GetOr(_rubric.Thresholds, "pairwise_tie_margin", 0.5));

        (string? Verdict, string? Reason) RunPair((CallUnit U, string Mid) t)
        {
            var (u, mid) = t;
            CellInput inp = u.Inputs[mid];
            if (!inp.Ok)
            {
                return ("loss", "Candidate call failed.");
            }
            object? cwObj = u.Cells[mid]["weighted_score"];
            object? pwObj = u.Cells["production"]["weighted_score"];
            if (_mock)
            {
                if (cwObj is null || pwObj is null)
                {
                    return (null, null);
                }
                double cw = Py.ToDouble(cwObj);
                double pw = Py.ToDouble(pwObj);
                double d = Canonical.R4(cw - pw)!.Value;
                string v = Math.Abs(d) < margin ? "tie" : d > 0 ? "win" : "loss";
                return (v, $"Mock judge: candidate {Canonical.FmtDouble(cw)} vs production {Canonical.FmtDouble(pw)} (delta {Canonical.FmtDouble(d)}).");
            }
            CellInput pi = u.Inputs["production"];
            string ca = TextUtil.ComparableText(inp.Answer, inp.ToolCalls);
            string pa = TextUtil.ComparableText(pi.Answer, pi.ToolCalls);
            (string Winner, string Reason)? first;
            (string Winner, string Reason)? second = null;
            try
            {
                first = Judge.ParsePairwise(_llm!.Complete(Judge.PairwisePrompt(_rubric, inp, ca, pa)));
                if (bias)
                {
                    second = Judge.ParsePairwise(_llm.Complete(Judge.PairwisePrompt(_rubric, inp, pa, ca)));
                }
            }
            catch (Exception e)
            {
                return (null, $"pairwise judge failed: {e.Message}");
            }
            if (first is null || (bias && second is null))
            {
                return (null, "pairwise judge returned unparseable output");
            }
            string verdict = Judge.CombinePairwise(first.Value.Winner, second?.Winner);
            return (verdict, first.Value.Reason);
        }

        var presults = Map<(CallUnit U, string Mid), (string? Verdict, string? Reason)>(RunPair, ptasks, workers);
        for (int i = 0; i < ptasks.Count; i++)
        {
            JsonMap cell = ptasks[i].U.Cells[ptasks[i].Mid];
            cell["pairwise"] = presults[i].Verdict;
            cell["pairwise_reason"] = presults[i].Reason;
        }
    }

    private void ApplyPoint(CallUnit u, string mid, PointResult? res, string? err, List<string> order)
    {
        JsonMap cell = u.Cells[mid];
        if (res is null)
        {
            cell["judge_error"] = err;
            _judgeErrors++;
            return;
        }
        OrderedMap<double> w = WeightsFor(u);
        double? ws = Judge.Weighted(res.Scores, w, order);
        if (ws is not null && Py.Truthy(cell["hard_checks"]))
        {
            ws = Py.Min(ws.Value, Py.ToDouble(Py.GetOr(_rubric.HardChecks, "cap_score", 2.0)));
        }
        var scores = new JsonMap();
        foreach (var kv in res.Scores)
        {
            scores[kv.Key] = Canonical.R4(kv.Value);
        }
        cell["scores"] = scores;
        var rationale = new JsonMap();
        foreach (var kv in res.Rationale)
        {
            rationale[kv.Key] = kv.Value;
        }
        cell["rationale"] = rationale;
        cell["judge_summary"] = res.Summary.Length > 0 ? res.Summary : null;
        cell["weighted_score"] = Canonical.R4(ws);
        cell["judged"] = ws is not null;
        if (ws is not null)
        {
            double stored = Py.ToDouble(cell["weighted_score"]);
            if (_mock && !Py.Truthy(cell["judge_summary"]))
            {
                cell["judge_summary"] = $"Mock judge (deterministic heuristic, not a quality measure): weighted score {Canonical.FmtDouble(stored)}.";
            }
            cell["passed"] = stored >= Py.ToDouble(_rubric.Thresholds["pass_score"]) && !Py.Truthy(cell["hard_checks"]);
        }
    }

    // ------------------------------------------------------------------ plugins
    public void RunPluginMetrics(List<CallUnit> units)
    {
        if (_plugins.Count == 0)
        {
            return;
        }
        foreach (CallUnit u in units)
        {
            CellInput pin = u.Inputs["production"];
            foreach (var kv in u.Inputs)
            {
                string mid = kv.Key;
                CellInput inp = kv.Value;
                JsonMap cell = u.Cells[mid];
                Capture cap = mid == "production" ? u.Group.Production! : u.Group.Candidates[mid];
                var ctx = new MetricContext
                {
                    CaseId = u.CaseId,
                    Category = u.Category,
                    CorrelationId = u.CorrelationId,
                    Repetition = u.Repetition,
                    ModelId = mid,
                    Role = cap.Role,
                    Status = cap.Status,
                    Ok = cap.Ok,
                    Answer = inp.Answer,
                    ToolCalls = inp.ToolCalls,
                    ProductionAnswer = pin.Ok ? pin.Answer : null,
                    Expected = inp.Expected,
                    Request = u.Request,
                    LatencyMs = cap.TotalMs,
                    TokensIn = cap.PromptTokens,
                    TokensOut = cap.CompletionTokens,
                    Metrics = (JsonMap)cell["metrics"]!,
                };
                ((JsonMap)cell["metrics"]!)["custom"] = PluginLoader.RunPlugins(_plugins, ctx);
            }
        }
    }

    // ------------------------------------------------------------------ main
    public JsonMap Run()
    {
        var (units, _, dsName) = LoadUnits();
        if (units.Count == 0)
        {
            throw new UmbraException("no production captures found in the input");
        }
        List<string> models = ModelOrder(units);
        int nCases = units.Select(u => u.CaseId).Distinct(StringComparer.Ordinal).Count();
        var (mr, mrMethod, mrWarn) = MonthlyRequests(units, nCases);
        if (mrWarn is not null)
        {
            _warnings.Add(mrWarn);
        }
        _opts.Log($"[umbra] {units.Count} calls, {nCases} cases, models: production + {(models.Count > 0 ? string.Join(", ", models) : "-")}");
        BuildCells(units, models, mr);
        ComputeSimilarity(units);
        _opts.Log($"[umbra] judging with {(_mock ? "mock judge" : _js.Type + ":" + _js.Model)} ...");
        RunJudge(units, models);
        if (_judgeErrors > 0)
        {
            _warnings.Add($"{_judgeErrors} judge calls failed; those calls are excluded from judged metrics.");
        }
        RunPluginMetrics(units);
        var unpriced = new[] { "production" }.Concat(models).Where(mid => !Pricing.IsPriced(_cfg.Model(mid)?.Pricing)).ToList();
        if (unpriced.Count > 0)
        {
            _warnings.Add("Unpriced models (cost and savings not computed): " + string.Join(", ", unpriced) + ".");
        }
        return Document(units, models, dsName, mr, mrMethod);
    }

    private static JsonMap PricingSummary(JsonMap? p)
    {
        var output = new JsonMap();
        foreach (string k in new[] { "input_per_1m", "output_per_1m", "cached_input_per_1m", "per_hour" })
        {
            object? v = p?.Get(k);
            if (v is not null)
            {
                output[k] = Canonical.Rnd(Py.ToDouble(v), 6);
            }
        }
        return output;
    }

    private static object? NumTree(object? v) => v switch
    {
        JsonMap m => new JsonMap(m.Select(kv => new KeyValuePair<string, object?>(kv.Key, NumTree(kv.Value)))),
        bool b => b,
        double d => Canonical.R4(d),
        float f => Canonical.R4(f),
        _ => v,
    };

    private static List<object?> ListOf(object? v) => v switch
    {
        List<object?> l => new List<object?>(l),
        string s => s.EnumerateRunes().Select(r => (object?)r.ToString()).ToList(),
        JsonMap m => m.Keys.Select(k => (object?)k).ToList(),
        null => new List<object?>(),
        _ => throw new UmbraException($"'{v.GetType().Name}' object is not iterable"),
    };

    public JsonMap Document(List<CallUnit> units, List<string> models, string? dsName, long mr, string mrMethod)
    {
        var cases = new List<JsonMap>();
        var catOrder = new List<string>();
        var catCases = new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
        var catCalls = new Dictionary<string, long>(StringComparer.Ordinal);
        foreach (CallUnit u in units)
        {
            if (cases.Count == 0 || Py.Str(cases[^1]["case_id"]) != u.CaseId)
            {
                JsonMap kase = u.Case ?? new JsonMap();
                JsonMap? expected = kase.Get("expected") as JsonMap;
                cases.Add(new JsonMap
                {
                    ["case_id"] = u.CaseId,
                    ["category"] = u.Category,
                    ["difficulty"] = kase.Get("difficulty"),
                    ["tags"] = ListOf(Py.Or(kase.Get("tags"), new List<object?>())),
                    ["expected_type"] = (Py.Or(kase.Get("expected"), new JsonMap()) as JsonMap)?.Get("type"),
                    ["prompt"] = Py.Or(Canonical.Truncate(Loader.LastUserText(u.Request), PromptLimit), ""),
                    ["expected"] = Evaluator.Dataset.ExpectedSummary(expected),
                    ["judged"] = u.Sampled,
                    ["calls"] = new List<object?>(),
                });
            }
            if (!catCases.ContainsKey(u.Category))
            {
                catOrder.Add(u.Category);
                catCases[u.Category] = new HashSet<string>(StringComparer.Ordinal);
                catCalls[u.Category] = 0;
            }
            catCases[u.Category].Add(u.CaseId);
            catCalls[u.Category] += 1;
            var candidates = new JsonMap();
            foreach (string mid in models)
            {
                if (u.Cells.TryGetValue(mid, out JsonMap cell))
                {
                    candidates[mid] = cell;
                }
            }
            ((List<object?>)cases[^1]["calls"]!).Add(new JsonMap
            {
                ["correlation_id"] = u.CorrelationId,
                ["repetition"] = (long)u.Repetition,
                ["timestamp"] = u.Group.Production!.Timestamp.Length > 0 ? u.Group.Production.Timestamp : null,
                ["production"] = u.Cells["production"],
                ["candidates"] = candidates,
            });
        }
        var (aggs, summary) = Aggregate.BuildAggregates(_cfg, _rubric, units, models, mr, mrMethod, catOrder);
        JsonMap th = _rubric.Thresholds;
        var candidateSummaries = new List<object?>();
        foreach (string mid in models)
        {
            ModelInfo? info = _cfg.Model(mid);
            candidateSummaries.Add(new JsonMap
            {
                ["id"] = mid,
                ["display_name"] = info?.DisplayName ?? mid,
                ["model"] = info?.Model ?? mid,
                ["provider_type"] = info?.ProviderType ?? "external",
                ["pricing"] = PricingSummary(info?.Pricing ?? new JsonMap()),
            });
        }
        var hardChecks = new JsonMap();
        foreach (var kv in _rubric.HardChecks)
        {
            hardChecks[kv.Key] = kv.Key == "cap_score" ? (object?)Canonical.R4(Py.ToDouble(kv.Value)) : Py.Truthy(kv.Value);
        }
        var doc = new JsonMap
        {
            ["schema"] = SchemaId,
            ["run_id"] = !string.IsNullOrEmpty(_opts.RunId) ? _opts.RunId : DefaultRunId(FixedNow()),
            ["generated_at"] = NowIso(FixedNow()),
            ["tool"] = new JsonMap { ["name"] = ToolName, ["language"] = ToolLanguage, ["version"] = ToolVersion },
            ["config_summary"] = new JsonMap
            {
                ["production"] = new JsonMap
                {
                    ["id"] = "production",
                    ["display_name"] = _cfg.Production.DisplayName,
                    ["model"] = _cfg.Production.Model,
                    ["provider_type"] = _cfg.Production.ProviderType,
                    ["pricing"] = PricingSummary(_cfg.Production.Pricing),
                },
                ["candidates"] = candidateSummaries,
                ["judge"] = new JsonMap
                {
                    ["type"] = _js.Type,
                    ["model"] = _js.Model,
                    ["mock"] = _mock,
                    ["pairwise"] = Py.Truthy(Py.GetOr(_rubric.Judge, "pairwise", true)),
                    ["position_bias_mitigation"] = Py.Truthy(Py.GetOr(_rubric.Judge, "position_bias_mitigation", true)),
                    ["sample_rate"] = Canonical.R4(Py.ToDouble(Py.GetOr(_rubric.Judge, "sample_rate", 1.0))),
                    ["similarity_method"] = _simMethod,
                },
                ["rubric"] = new JsonMap
                {
                    ["name"] = _rubric.Name,
                    ["version"] = _rubric.Version,
                    ["criteria"] = _rubric.Criteria.Select(c => (object?)new JsonMap
                    {
                        ["id"] = c.Id,
                        ["weight"] = Canonical.R4(c.Weight),
                        ["description"] = c.Description,
                    }).ToList(),
                    ["hard_checks"] = hardChecks,
                    ["thresholds"] = NumTree(th),
                },
                ["plugins"] = _plugins.Select(p => (object?)p.Id).ToList(),
            },
            ["dataset"] = new JsonMap
            {
                ["name"] = dsName ?? "organic",
                ["cases"] = (long)cases.Count,
                ["calls"] = (long)units.Count,
                ["categories"] = (long)catOrder.Count,
            },
            ["currency"] = _cfg.Currency,
            ["monthly_requests"] = new JsonMap { ["value"] = mr, ["method"] = mrMethod },
            ["warnings"] = _warnings.Cast<object?>().ToList(),
            ["models"] = aggs.Cast<object?>().ToList(),
            ["summary"] = summary,
            ["categories"] = catOrder.Select(c => (object?)new JsonMap
            {
                ["id"] = c,
                ["cases"] = (long)catCases[c].Count,
                ["calls"] = catCalls[c],
            }).ToList(),
            ["cases"] = cases.Cast<object?>().ToList(),
        };
        return doc;
    }
}
