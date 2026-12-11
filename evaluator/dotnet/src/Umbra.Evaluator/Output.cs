using System.Globalization;
using System.Text;

namespace Umbra.Evaluator;

/// <summary>Writers: results.json, results.csv, scoreboard.html and the console leaderboard (SPEC §10–12).</summary>
public static class Output
{
    public const string JsonPlaceholder = "/*__UMBRA_RESULTS_JSON__*/null";
    public const string LogoPlaceholder = "__UMBRA_LOGO_DATA_URI__";
    public static readonly string TemplateRel = Path.Combine("scoreboard", "template", "scoreboard.html");
    public static readonly string LogoRel = Path.Combine("docs", "assets", "umbra-logo-small.png");
    public static readonly string SchemaRel = Path.Combine("evaluator", "schema", "results.schema.json");

    public static string ResultsText(JsonMap doc) => Canonical.Dumps(doc) + "\n";

    /// <summary>
    /// <paramref name="env"/> override, else the first <paramref name="rel"/> found walking up from each hint, the cwd
    /// and the application directory.
    /// </summary>
    public static string? FindRepoFile(string rel, string? env = null, IEnumerable<string>? hints = null)
    {
        if (env is not null && !string.IsNullOrEmpty(Environment.GetEnvironmentVariable(env)))
        {
            string p = Environment.GetEnvironmentVariable(env)!;
            return File.Exists(p) || Directory.Exists(p) ? p : null;
        }
        var starts = new List<string>(hints ?? Enumerable.Empty<string>())
        {
            Directory.GetCurrentDirectory(),
            AppContext.BaseDirectory,
        };
        foreach (string s in starts)
        {
            DirectoryInfo? d = new(Path.GetFullPath(s));
            while (d is not null)
            {
                string cand = Path.Combine(d.FullName, rel);
                if (File.Exists(cand) || Directory.Exists(cand))
                {
                    return cand;
                }
                d = d.Parent;
            }
        }
        return null;
    }

    // ---------------------------------------------------------------- CSV
    public static readonly string[] CsvBase =
    {
        "run_id", "case_id", "category", "difficulty", "correlation_id", "repetition", "model_id", "role",
        "status", "http_status", "passed", "weighted_score", "pairwise", "similarity", "latency_ms", "ttft_ms",
        "tokens_in", "tokens_out", "cost", "refusal", "json_valid", "hard_checks", "error",
    };

    private static string CsvVal(object? v) => v switch
    {
        null => "",
        bool b => b ? "true" : "false",
        string s => s,
        _ when Py.IsNumber(v) => Canonical.FmtNum(v),
        _ => Py.Str(v),
    };

    private static string CsvField(string s)
    {
        if (s.IndexOfAny(new[] { ',', '"', '\n', '\r' }) >= 0)
        {
            return "\"" + s.Replace("\"", "\"\"") + "\"";
        }
        return s;
    }

    public static string ResultsCsv(JsonMap doc)
    {
        JsonMap cs = (JsonMap)doc["config_summary"]!;
        var crit = ((List<object?>)((JsonMap)cs["rubric"]!)["criteria"]!).Select(c => Py.Str(((JsonMap)c!)["id"])).ToList();
        var header = CsvBase.Concat(crit.Select(c => "score_" + c));
        var lines = new List<string> { string.Join(",", header) };
        var order = new List<string> { "production" };
        order.AddRange(((List<object?>)cs["candidates"]!).Select(c => Py.Str(((JsonMap)c!)["id"])));
        foreach (object? caseObj in (List<object?>)doc["cases"]!)
        {
            JsonMap kase = (JsonMap)caseObj!;
            foreach (object? callObj in (List<object?>)kase["calls"]!)
            {
                JsonMap call = (JsonMap)callObj!;
                var cells = new List<(string Mid, string Role, JsonMap Cell)> { ("production", "production", (JsonMap)call["production"]!) };
                foreach (var kv in (JsonMap)call["candidates"]!)
                {
                    cells.Add((kv.Key, "candidate", (JsonMap)kv.Value!));
                }
                var sorted = cells.OrderBy(x => order.Contains(x.Mid) ? order.IndexOf(x.Mid) : order.Count).ToList();
                foreach (var (mid, role, c) in sorted)
                {
                    var row = new List<object?>
                    {
                        doc["run_id"], kase["case_id"], kase["category"], kase["difficulty"], call["correlation_id"],
                        call["repetition"], mid, role, c["status"], c["http_status"], c["passed"], c["weighted_score"],
                        c["pairwise"], c["similarity"], c["latency_ms"], c["ttft_ms"], c["tokens_in"], c["tokens_out"],
                        c["cost"], c["refusal"], c["json_valid"],
                        string.Join(";", ((List<object?>)c["hard_checks"]!).Select(Py.Str)), c["error"],
                    };
                    JsonMap scores = (JsonMap)c["scores"]!;
                    row.AddRange(crit.Select(k => scores.Get(k)));
                    lines.Add(string.Join(",", row.Select(v => CsvField(CsvVal(v)))));
                }
            }
        }
        return string.Join("\n", lines) + "\n";
    }

    // ---------------------------------------------------------------- HTML
    public static string LogoDataUri(string? path)
    {
        if (path is null || !File.Exists(path))
        {
            return "";
        }
        return "data:image/png;base64," + Convert.ToBase64String(File.ReadAllBytes(path));
    }

    public static string EmbedJson(string resultsJson)
    {
        string text = resultsJson.EndsWith('\n') ? resultsJson.Substring(0, resultsJson.Length - 1) : resultsJson;
        return text.Replace("</", "<\\/", StringComparison.Ordinal).Replace("<!--", "<\\u0021--", StringComparison.Ordinal);
    }

    /// <summary>The injection contract of SPEC §11.</summary>
    public static string RenderHtml(string template, string resultsJson, string logoUri)
    {
        string html = template.Replace(LogoPlaceholder, logoUri, StringComparison.Ordinal);
        int i = html.IndexOf(JsonPlaceholder, StringComparison.Ordinal);
        if (i < 0)
        {
            throw new UmbraException("scoreboard template has no JSON placeholder");
        }
        return html.Substring(0, i) + EmbedJson(resultsJson) + html.Substring(i + JsonPlaceholder.Length);
    }

    public static string WriteScoreboard(string resultsJson, string outHtml, IEnumerable<string>? hints = null, string? templatePath = null)
    {
        var hintList = hints?.ToList() ?? new List<string>();
        string? tpl = templatePath ?? FindRepoFile(TemplateRel, "UMBRA_SCOREBOARD_TEMPLATE", hintList);
        if (tpl is null || !File.Exists(tpl))
        {
            throw new FileNotFoundException("scoreboard/template/scoreboard.html not found (set UMBRA_SCOREBOARD_TEMPLATE)");
        }
        string? logo = FindRepoFile(LogoRel, "UMBRA_LOGO", hintList);
        string html = RenderHtml(Py.ReadText(tpl), resultsJson, LogoDataUri(logo));
        File.WriteAllBytes(outHtml, Py.Utf8NoBom.GetBytes(html));
        return outHtml;
    }

    // ---------------------------------------------------------------- console
    private static bool UseColor() =>
        !Console.IsOutputRedirected && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("NO_COLOR"));

    private static string Pct(object? v) =>
        v is null ? "-" : (Py.ToDouble(v) * 100).ToString("F1", CultureInfo.InvariantCulture) + "%";

    private static string N(object? v, int d = 1) =>
        v is null ? "-" : Py.ToDouble(v).ToString("F" + d.ToString(CultureInfo.InvariantCulture), CultureInfo.InvariantCulture);

    private static string PadRight(string s, int width) => s + new string(' ', Math.Max(0, width - Py.Len(s)));

    private static string PadLeft(string s, int width) => new string(' ', Math.Max(0, width - Py.Len(s))) + s;

    public static string ConsoleTable(JsonMap doc)
    {
        bool color = UseColor();
        string cur = Py.Str(doc["currency"]);
        string[] cols =
        {
            "Model", "QI", "Judge", "Pass", "W/T/L", "Sim", "p50 ms", "p95 ms", "TTFT", $"{cur}/1k", "Monthly",
            "Saving", "Err", "Verdict",
        };
        var models = ((List<object?>)doc["models"]!).Cast<JsonMap>().ToList();
        var rows = new List<string[]>();
        foreach (JsonMap m in models)
        {
            bool isProd = Py.Is(m["role"], "production");
            string wtl = isProd ? "-" : $"{Py.Str(m["wins"])}/{Py.Str(m["ties"])}/{Py.Str(m["losses"])}";
            JsonMap rec = (JsonMap)m["recommendation"]!;
            string verdict = Py.Str(rec["label"]);
            var badges = (List<object?>)m["badges"]!;
            if (badges.Count > 0)
            {
                verdict += " [" + string.Join(", ", badges.Select(b => Py.Str(b).Replace("_", " ").ToUpperInvariant())) + "]";
            }
            JsonMap latency = (JsonMap)m["latency_ms"]!;
            JsonMap ttft = (JsonMap)m["ttft_ms"]!;
            rows.Add(new[]
            {
                Py.Str(m["display_name"]) + (isProd ? " (prod)" : ""),
                N(m["quality_index"]), N(m["judge_score"], 2), Pct(m["pass_rate"]), wtl, N(m["similarity"], 2),
                N(latency["p50"], 0), N(latency["p95"], 0), N(ttft["p50"], 0),
                N(m["cost_per_1k"], 3), N(m["projected_monthly_cost"], 0), Pct(m["savings_pct"]),
                Pct(m["error_rate"]), verdict,
            });
        }
        var widths = Enumerable.Range(0, cols.Length)
            .Select(i => Math.Max(Py.Len(cols[i]), rows.Count > 0 ? rows.Max(r => Py.Len(r[i])) : 0)).ToArray();
        const string sep = "  ";

        string FmtRow(string[] r) => string.Join(sep, Enumerable.Range(0, cols.Length)
            .Select(i => i == 0 || i == cols.Length - 1 ? PadRight(r[i], widths[i]) : PadLeft(r[i], widths[i])));

        var output = new List<string>();
        JsonMap dataset = (JsonMap)doc["dataset"]!;
        string title = $"UMBRA scoreboard — run {Py.Str(doc["run_id"])} — {Py.Str(dataset["cases"])} cases / {Py.Str(dataset["calls"])} calls";
        output.Add(color ? "\u001b[1;35m" + title + "\u001b[0m" : title);
        string hdr = FmtRow(cols);
        output.Add(color ? "\u001b[1m" + hdr + "\u001b[0m" : hdr);
        output.Add(new string('-', Py.Len(hdr)));
        for (int k = 0; k < models.Count; k++)
        {
            string line = FmtRow(rows[k]);
            if (color)
            {
                string st = Py.Str(((JsonMap)models[k]["recommendation"]!)["status"]);
                string code = st switch
                {
                    "ready_to_replace" => "36",
                    "ready_for_subset" => "34",
                    "not_ready" => "90",
                    _ => "37",
                };
                line = $"\u001b[{code}m{line}\u001b[0m";
            }
            output.Add(line);
        }
        if (Py.Truthy(((JsonMap)((JsonMap)doc["config_summary"]!)["judge"]!)["mock"]))
        {
            output.Add("! Mock judge: scores are deterministic heuristics, not a quality measure.");
        }
        foreach (object? w in (List<object?>)doc["warnings"]!)
        {
            output.Add("! " + Py.Str(w));
        }
        if (doc["summary"] is JsonMap summary && summary["recommended"] is JsonMap recd)
        {
            var cats = (List<object?>)recd["categories"]!;
            output.Add($"Recommended: {Py.Str(recd["display_name"])} — {Py.Str(recd["label"])}" +
                       (cats.Count > 0 ? $" ({string.Join(", ", cats.Select(Py.Str))})" : ""));
        }
        return string.Join("\n", output);
    }
}
