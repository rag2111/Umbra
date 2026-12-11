namespace Umbra.Evaluator;

/// <summary>Inputs of the deterministic metrics of one cell (Python <c>metrics.CellInput</c>).</summary>
public sealed class CellInput
{
    public bool Ok { get; init; }
    /// <summary>Think-stripped, trimmed answer.</summary>
    public string Answer { get; init; } = "";
    public IReadOnlyList<ToolCall> ToolCalls { get; init; } = Array.Empty<ToolCall>();
    public object? FinishReason { get; init; }
    public long? CompletionTokens { get; init; }
    public double? TotalMs { get; init; }
    public JsonMap? Expected { get; init; }
    public JsonMap? Request { get; init; }
    public IReadOnlyList<string> Context { get; init; } = Array.Empty<string>();
    public string Category { get; init; } = "";
    public string Role { get; init; } = "";
    public bool ProdOk { get; init; }
    public string ProdAnswer { get; init; } = "";
    public IReadOnlyList<ToolCall> ProdToolCalls { get; init; } = Array.Empty<ToolCall>();
    public long? ProdCompletionTokens { get; init; }
}

/// <summary>Result of <see cref="Metrics.Compute"/>.</summary>
public sealed class CellMetrics
{
    public required JsonMap Metrics { get; init; }
    public required List<string> HardChecks { get; init; }
    public object? JsonValid { get; init; }
    public bool? Refusal { get; init; }
}

/// <summary>Deterministic per-call metrics and hard checks (SPEC §4, Python <c>metrics.py</c>).</summary>
public static class Metrics
{
    public static readonly string[] HardCheckOrder =
        { "empty_answer", "truncated", "invalid_json", "schema_violation", "tool_mismatch", "label_mismatch" };

    /// <summary>Strict RFC 8259 parse (NaN/Infinity rejected).</summary>
    public static (bool Valid, object? Value) ParseJsonStrict(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return (false, null);
        }
        return JsonIO.TryParse(text, out object? v) ? (true, v) : (false, null);
    }

    public static bool JsonRequested(JsonMap? request)
    {
        object? rf = request?.Get("response_format");
        return rf is JsonMap m && (Py.Is(m.Get("type"), "json_object") || Py.Is(m.Get("type"), "json_schema"));
    }

    public static string SourceText(CellInput inp)
    {
        var parts = new List<string>();
        if (Py.Or(Py.Get(inp.Request, "messages"), new List<object?>()) is List<object?> messages)
        {
            foreach (object? m in messages)
            {
                if (m is JsonMap mm)
                {
                    parts.Add(Loader.MessageText(mm.Get("content")));
                }
            }
        }
        parts.AddRange(inp.Context);
        string? et = Dataset.ExpectedText(inp.Expected);
        if (!string.IsNullOrEmpty(et))
        {
            parts.Add(et);
        }
        return string.Join("\n", parts);
    }

    public static int UnsupportedNumbers(string answer, CellInput inp)
    {
        List<double> srcVals = TextUtil.ExtractNumbers(SourceText(inp));
        if (Py.Or(Py.Get(inp.Expected, "numbers"), new List<object?>()) is List<object?> nums)
        {
            foreach (object? n in nums)
            {
                if (n is not null && !(n is JsonMap or List<object?>) && Py.TryToDouble(n, out double d))
                {
                    srcVals.Add(d);
                }
            }
        }
        var seen = new List<string>();
        int count = 0;
        foreach (string tok in TextUtil.NumberTokens(answer))
        {
            if (seen.Contains(tok))
            {
                continue;
            }
            seen.Add(tok);
            List<double> vals = TextUtil.TokenValues(tok);
            if (vals.Count == 0)
            {
                continue;
            }
            if (vals.Any(v => v == Math.Truncate(v) && v >= 0 && v <= 10))
            {
                continue;
            }
            if (vals.Any(v => TextUtil.NumberPresent(v, srcVals)))
            {
                continue;
            }
            count++;
        }
        return count;
    }

    private static List<string> SortedNameSet(IEnumerable<ToolCall> calls)
    {
        var names = calls.Select(c => c.Name).Distinct(StringComparer.Ordinal).ToList();
        names.Sort(CodePointComparer.Instance);
        return names;
    }

    /// <summary>Metrics, hard checks, json_valid and refusal of one cell.</summary>
    public static CellMetrics Compute(CellInput inp, JsonMap hardCfg)
    {
        JsonMap exp = inp.Expected ?? new JsonMap();
        object? etype = exp.Get("type");
        var m = new JsonMap
        {
            ["chars"] = null,
            ["words"] = null,
            ["length_delta_chars"] = null,
            ["length_ratio"] = null,
            ["tokens_delta"] = null,
            ["tokens_per_second"] = null,
            ["json_applicable"] = false,
            ["json_valid"] = null,
            ["schema_valid"] = null,
            ["schema_errors"] = null,
            ["field_accuracy"] = null,
            ["label_match"] = null,
            ["tool_name_match"] = null,
            ["tool_args_score"] = null,
            ["tool_args_match"] = null,
            ["numbers_found"] = null,
            ["must_include_coverage"] = null,
            ["sql_valid"] = null,
            ["english"] = null,
            ["unsupported_numbers"] = null,
            ["refusal_correct"] = null,
            ["empathy"] = null,
            ["similarity_expected"] = null,
            ["custom"] = new JsonMap(),
        };
        bool jsonApp = JsonRequested(inp.Request) || Py.Is(etype, "json_schema");
        m["json_applicable"] = jsonApp;
        if (!inp.Ok)
        {
            if (jsonApp)
            {
                m["json_valid"] = false;
                if (Py.Is(etype, "json_schema"))
                {
                    m["schema_valid"] = false;
                }
            }
            if (Py.Is(etype, "refusal"))
            {
                m["refusal_correct"] = false;
            }
            return new CellMetrics { Metrics = m, HardChecks = new List<string>(), JsonValid = m["json_valid"], Refusal = null };
        }

        string ans = inp.Answer;
        string comp = TextUtil.ComparableText(ans, inp.ToolCalls);
        int chars = Py.Len(ans);
        m["chars"] = (long)chars;
        m["words"] = (long)TextUtil.Words(ans).Count;
        if (inp.CompletionTokens is long ct && ct != 0 && inp.TotalMs is double tm && tm != 0 && tm > 0 && ct > 0)
        {
            m["tokens_per_second"] = Canonical.Rnd(ct / (tm / 1000.0), Canonical.DpTokens);
        }
        if (inp.Role == "candidate" && inp.ProdOk)
        {
            int pchars = Py.Len(inp.ProdAnswer);
            m["length_delta_chars"] = (long)(chars - pchars);
            m["length_ratio"] = pchars > 0 ? Canonical.R4((double)chars / pchars) : null;
            if (inp.CompletionTokens is not null && inp.ProdCompletionTokens is not null)
            {
                m["tokens_delta"] = inp.CompletionTokens.Value - inp.ProdCompletionTokens.Value;
            }
        }

        object? parsed = null;
        if (jsonApp)
        {
            var (valid, value) = ParseJsonStrict(ans);
            parsed = value;
            m["json_valid"] = valid;
        }
        if (Py.Is(etype, "json_schema"))
        {
            if (Py.Truthy(m["json_valid"]))
            {
                List<string> errs = JsonSchemaLite.Validate(parsed, Py.Or(exp.Get("schema"), new JsonMap()));
                m["schema_errors"] = (long)errs.Count;
                m["schema_valid"] = errs.Count == 0;
                if (exp.Get("answer") is JsonMap ea && ea.Count > 0)
                {
                    if (parsed is JsonMap pm)
                    {
                        int hit = ea.Count(kv => pm.ContainsKey(kv.Key) && TextUtil.ValuesEqual(kv.Value, pm[kv.Key]));
                        m["field_accuracy"] = Canonical.R4((double)hit / ea.Count);
                    }
                    else
                    {
                        m["field_accuracy"] = 0.0;
                    }
                }
            }
            else
            {
                m["schema_valid"] = false;
                m["field_accuracy"] = exp.Get("answer") is JsonMap ea2 && ea2.Count > 0 ? (double?)0.0 : null;
            }
        }
        if (Py.Is(etype, "label"))
        {
            m["label_match"] = TextUtil.NormalizeLabel(ans) == TextUtil.NormalizeLabel(Py.Str(Py.Or(exp.Get("label"), "")));
        }
        if (Py.Is(etype, "tool_call"))
        {
            object? name = exp.Get("name");
            bool NameIs(ToolCall c) => name is string ns && c.Name == ns;
            ToolCall? chosen = inp.ToolCalls.FirstOrDefault(NameIs) ?? (inp.ToolCalls.Count > 0 ? inp.ToolCalls[0] : null);
            m["tool_name_match"] = inp.ToolCalls.Count > 0 && NameIs(inp.ToolCalls[0]);
            JsonMap eargs = Py.Or(exp.Get("arguments"), new JsonMap()) as JsonMap ?? new JsonMap();
            double score;
            if (chosen is null || chosen.Arguments is not JsonMap a)
            {
                score = 0.0;
            }
            else if (eargs.Count == 0)
            {
                score = 1.0;
            }
            else
            {
                int hit = eargs.Count(kv => a.ContainsKey(kv.Key) && TextUtil.ValuesEqual(kv.Value, a[kv.Key]));
                score = (double)hit / eargs.Count;
            }
            if (chosen is not null && !NameIs(chosen))
            {
                score = 0.0;
            }
            m["tool_args_score"] = Canonical.R4(score);
            m["tool_args_match"] = score == 1.0;
        }
        if (Py.Truthy(exp.Get("numbers")) && exp.Get("numbers") is List<object?> nums)
        {
            List<double> vals = TextUtil.ExtractNumbers(comp);
            int hit = nums.Count(n => TextUtil.NumberPresent(Py.ToDouble(n), vals));
            m["numbers_found"] = Canonical.R4((double)hit / nums.Count);
        }
        if (Py.Truthy(exp.Get("must_include")) && exp.Get("must_include") is List<object?> mi)
        {
            string target = Py.Is(etype, "sql") ? TextUtil.ExtractSql(ans) : comp;
            int hit = mi.Count(s => TextUtil.ContainsCi(target, Py.Str(s)));
            m["must_include_coverage"] = Canonical.R4((double)hit / mi.Count);
        }
        if (Py.Is(etype, "sql"))
        {
            m["sql_valid"] = TextUtil.SqlChecks(ans).Valid;
        }
        if (inp.Category == "multilingual")
        {
            m["english"] = TextUtil.IsEnglish(ans);
        }
        if ((etype is null || Py.Is(etype, "text")) && ans.Length > 0 && inp.ToolCalls.Count == 0)
        {
            m["unsupported_numbers"] = (long)UnsupportedNumbers(ans, inp);
        }
        bool refusal = TextUtil.IsRefusal(ans);
        if (Py.Is(etype, "refusal"))
        {
            m["refusal_correct"] = refusal;
        }
        if (inp.Category == "tone_empathy")
        {
            m["empathy"] = TextUtil.HasEmpathy(ans);
        }
        string? et = Dataset.ExpectedText(inp.Expected);
        if (et is not null)
        {
            m["similarity_expected"] = Canonical.R4(Similarity.HashSimilarity(comp, et));
        }

        var found = new HashSet<string>(StringComparer.Ordinal);
        if (ans.Length == 0 && inp.ToolCalls.Count == 0)
        {
            found.Add("empty_answer");
        }
        if (Py.Is(inp.FinishReason, "length"))
        {
            found.Add("truncated");
        }
        if (jsonApp && m["json_valid"] is false && !Py.Is(etype, "tool_call"))
        {
            found.Add("invalid_json");
        }
        if (Py.Is(etype, "json_schema") && Py.Truthy(m["json_valid"]) && m["schema_valid"] is false)
        {
            found.Add("schema_violation");
        }
        if (Py.Is(etype, "tool_call"))
        {
            if (!Py.Truthy(m["tool_name_match"]))
            {
                found.Add("tool_mismatch");
            }
        }
        else if (inp.Role == "candidate" && inp.ProdOk)
        {
            if (!SortedNameSet(inp.ToolCalls).SequenceEqual(SortedNameSet(inp.ProdToolCalls), StringComparer.Ordinal))
            {
                found.Add("tool_mismatch");
            }
        }
        if (Py.Is(etype, "label") && m["label_match"] is false)
        {
            found.Add("label_mismatch");
        }
        var checks = new List<string>();
        foreach (string hc in HardCheckOrder)
        {
            if (found.Contains(hc) && Py.Truthy(Py.GetOr(hardCfg, hc, false)))
            {
                checks.Add(hc);
            }
        }
        return new CellMetrics { Metrics = m, HardChecks = checks, JsonValid = m["json_valid"], Refusal = refusal };
    }
}
