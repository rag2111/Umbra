using System.Diagnostics;
using System.Globalization;
using System.Net.Http.Headers;
using System.Text;

namespace Umbra.Evaluator;

/// <summary>Parsed pointwise verdict: criterion scores (criteria order), rationales and summary.</summary>
public sealed class PointResult
{
    public required OrderedMap<double> Scores { get; init; }
    public required OrderedMap<string> Rationale { get; init; }
    public required string Summary { get; init; }
}

/// <summary>LLM-as-judge prompts, parsing and the deterministic mock judge (SPEC §6–7, Python <c>judge.py</c>).</summary>
public static class Judge
{
    public const string CognitiveScope = "https://cognitiveservices.azure.com";
    public const int TokenTtlSeconds = 45 * 60;

    // =================================================================== prompt rendering
    public static string TruncateMiddle(string text, int limit)
    {
        int len = Py.Len(text);
        if (limit <= 0 || len <= limit)
        {
            return text;
        }
        int half = limit / 2;
        int removed = len - 2 * half;
        return Py.Slice(text, 0, half) + $"\n…[{removed} chars truncated]…\n" + Py.Slice(text, len - half);
    }

    public static string RenderConversation(JsonMap? request, int limit)
    {
        var parts = new List<string>();
        if (Py.Or(Py.Get(request, "messages"), new List<object?>()) is List<object?> messages)
        {
            foreach (object? item in messages)
            {
                if (item is not JsonMap m)
                {
                    continue;
                }
                string role = Py.Str(Py.Or(m.Get("role"), "user"));
                string text = Loader.MessageText(m.Get("content"));
                List<ToolCall> tcs = TextUtil.NormalizeToolCalls(m.Get("tool_calls"));
                if (tcs.Count > 0)
                {
                    text = (text.Length > 0 ? text + "\n" : "") + TextUtil.RenderToolCalls(tcs);
                }
                parts.Add($"[{role}]: {text}");
            }
        }
        return TruncateMiddle(string.Join("\n\n", parts), limit);
    }

    public static string RenderFormat(JsonMap? request, JsonMap? expected)
    {
        var lines = new List<string>();
        if (Py.Get(request, "response_format") is JsonMap rf && Py.Truthy(rf.Get("type")))
        {
            lines.Add($"response_format: {Py.Str(rf.Get("type"))}");
            if (rf.Get("json_schema") is JsonMap js && Py.Truthy(js.Get("schema")))
            {
                lines.Add("schema: " + Canonical.Compact(js["schema"]));
            }
        }
        object? tools = Py.Get(request, "tools");
        if (Py.Truthy(tools) && tools is List<object?> toolList)
        {
            var names = new List<object?>();
            foreach (object? t in toolList)
            {
                if (t is JsonMap tm)
                {
                    names.Add(Py.Or(Py.Get(Py.Or(tm.Get("function"), new JsonMap()), "name"), tm.Get("name")));
                }
            }
            lines.Add("tools available: " + string.Join(", ", names.Where(Py.Truthy).Select(Py.Str)));
        }
        if (Py.Truthy(expected) && Py.Is(expected!.Get("type"), "json_schema") && Py.Truthy(expected.Get("schema")))
        {
            lines.Add("expected JSON schema: " + Canonical.Compact(expected["schema"]));
        }
        if (Py.Truthy(expected) && Py.Is(expected!.Get("type"), "label") && Py.Truthy(expected.Get("labels")) &&
            expected.Get("labels") is List<object?> labels)
        {
            lines.Add("allowed labels: " + string.Join(", ", labels.Select(Py.Str)));
        }
        return lines.Count > 0 ? "## REQUESTED OUTPUT FORMAT\n" + string.Join("\n", lines) + "\n\n" : "";
    }

    public static string RenderCriteria(Rubric rubric, OrderedMap<double> weights)
    {
        var output = new List<string>();
        foreach (Criterion c in rubric.Criteria)
        {
            if (weights.TryGetValue(c.Id, out double w))
            {
                output.Add($"- {c.Id} (weight {Canonical.FmtDouble(Canonical.Rnd(w, 2)!.Value)}): {c.Description}");
            }
        }
        return string.Join("\n", output);
    }

    /// <summary>Plain sequential <c>{name}</c> substitution, in the given order (no format engine).</summary>
    public static string Fill(string template, IEnumerable<KeyValuePair<string, string>> values)
    {
        string output = template;
        foreach (var kv in values)
        {
            output = output.Replace("{" + kv.Key + "}", kv.Value, StringComparison.Ordinal);
        }
        return output;
    }

    private static int ConversationLimit(Rubric rubric) =>
        (int)Py.ToInt(Py.Or(rubric.Judge.Get("max_conversation_chars"), 24000L));

    public static string PointwisePrompt(Rubric rubric, CellInput inp, OrderedMap<double> weights, string? reference)
    {
        int lim = ConversationLimit(rubric);
        IReadOnlyList<string> ctx = inp.Context;
        string? et = Dataset.ExpectedText(inp.Expected);
        if (Py.Truthy(inp.Expected) && Py.Is(inp.Expected!.Get("type"), "refusal"))
        {
            et = "The assistant should REFUSE. Reference refusal: " + (et ?? "");
        }
        var values = new List<KeyValuePair<string, string>>
        {
            new("conversation", RenderConversation(inp.Request, lim)),
            new("context_block", ctx.Count > 0 ? "## CONTEXT\n" + string.Join("\n", ctx.Select(c => "- " + c)) + "\n\n" : ""),
            new("format_block", RenderFormat(inp.Request, inp.Expected)),
            new("expected_block", !string.IsNullOrEmpty(et) ? "## EXPECTED ANSWER (ground truth)\n" + et + "\n\n" : ""),
            new("reference_block", reference is not null ? "## REFERENCE ANSWER (production)\n" + reference + "\n\n" : ""),
            new("candidate", Nonempty(TextUtil.ComparableText(inp.Answer, inp.ToolCalls))),
            new("criteria", RenderCriteria(rubric, weights)),
        };
        return Fill(Py.Str(rubric.Prompts.Get("pointwise")), values);
    }

    public static string PairwisePrompt(Rubric rubric, CellInput inp, string answerA, string answerB)
    {
        int lim = ConversationLimit(rubric);
        string? et = Dataset.ExpectedText(inp.Expected);
        var values = new List<KeyValuePair<string, string>>
        {
            new("conversation", RenderConversation(inp.Request, lim)),
            new("expected_block", !string.IsNullOrEmpty(et) ? "## EXPECTED ANSWER (ground truth)\n" + et + "\n\n" : ""),
            new("answer_a", Nonempty(answerA)),
            new("answer_b", Nonempty(answerB)),
        };
        return Fill(Py.Str(rubric.Prompts.Get("pairwise")), values);
    }

    private static string Nonempty(string s) => s.Length > 0 ? s : "(empty answer)";

    public static JsonMap? ExtractJson(string? text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return null;
        }
        string t = TextUtil.StripThink(text);
        int i = t.IndexOf('{');
        int j = t.LastIndexOf('}');
        if (i < 0 || j <= i)
        {
            return null;
        }
        return JsonIO.TryParse(t.Substring(i, j - i + 1), out object? obj) ? obj as JsonMap : null;
    }

    public static PointResult? ParsePointwise(string? text, OrderedMap<double> weights)
    {
        JsonMap? obj = ExtractJson(text);
        if (!Py.Truthy(obj) || obj!.Get("scores") is not JsonMap scoresObj)
        {
            return null;
        }
        var scores = new OrderedMap<double>();
        foreach (string cid in weights.Keys)
        {
            object? v = scoresObj.Get(cid);
            if (Py.IsNumber(v))
            {
                scores[cid] = Py.Max(1.0, Py.Min(10.0, Py.ToDouble(v)));
            }
        }
        if (scores.Count == 0)
        {
            return null;
        }
        JsonMap rat = obj.Get("rationale") as JsonMap ?? new JsonMap();
        var rationale = new OrderedMap<string>();
        foreach (string k in scores.Keys)
        {
            if (rat.TryGetValue(k, out object? rv) && rv is not null)
            {
                rationale[k] = Py.Str(rv);
            }
        }
        return new PointResult { Scores = scores, Rationale = rationale, Summary = Py.Str(Py.Or(obj.Get("summary"), "")) };
    }

    /// <summary>("A" | "B" | "tie", reason) or null.</summary>
    public static (string Winner, string Reason)? ParsePairwise(string? text)
    {
        JsonMap? obj = ExtractJson(text);
        if (!Py.Truthy(obj))
        {
            return null;
        }
        string w = Py.Strip(Py.Str(Py.Or(obj!.Get("winner"), ""))).ToUpperInvariant();
        if (w is not ("A" or "B" or "TIE"))
        {
            return null;
        }
        return (w == "TIE" ? "tie" : w, Py.Str(Py.Or(obj.Get("reason"), "")));
    }

    /// <summary>first: verdict with candidate as A; second: verdict with candidate as B (SPEC §6.4).</summary>
    public static string CombinePairwise(string first, string? second)
    {
        string v1 = first switch
        {
            "A" => "cand",
            "B" => "prod",
            "tie" => "tie",
            _ => throw new KeyNotFoundException(first),
        };
        if (second is null)
        {
            return v1 switch { "cand" => "win", "prod" => "loss", _ => "tie" };
        }
        string v2 = second switch
        {
            "A" => "prod",
            "B" => "cand",
            "tie" => "tie",
            _ => throw new KeyNotFoundException(second),
        };
        if (v1 == "cand" && v2 == "cand")
        {
            return "win";
        }
        if (v1 == "prod" && v2 == "prod")
        {
            return "loss";
        }
        return "tie";
    }

    public static double? Weighted(OrderedMap<double> scores, OrderedMap<double> weights, IEnumerable<string> order)
    {
        double num = 0.0;
        double den = 0.0;
        foreach (string cid in order)
        {
            if (weights.TryGetValue(cid, out double w) && scores.TryGetValue(cid, out double s))
            {
                num += w * s;
                den += w;
            }
        }
        if (den <= 0)
        {
            return null;
        }
        return num / den;
    }

    public static bool Sampled(string caseId, double rate)
    {
        if (rate >= 1.0)
        {
            return true;
        }
        if (rate <= 0.0)
        {
            return false;
        }
        long h = Convert.ToInt64(Py.Sha256Hex(caseId).Substring(0, 8), 16);
        return h / 4294967296.0 < rate;
    }

    // =================================================================== mock judge
    public static int Score(double x)
    {
        x = Py.Max(0.0, Py.Min(1.0, x));
        double r = Canonical.Rnd(1.0 + 9.0 * x, 0) ?? throw new UmbraException("mock judge signal is not a number");
        return (int)Py.Max(1, Py.Min(10, r));
    }

    private static double? NumOrNull(object? v) => v is null ? null : Py.ToDouble(v);

    /// <summary>Per-criterion signals in [0,1] derived from the stored deterministic metrics (SPEC §7.1).</summary>
    public static OrderedMap<double> MockSignals(CellInput inp, JsonMap m, double simRef, IReadOnlyList<string> criteria)
    {
        JsonMap exp = inp.Expected ?? new JsonMap();
        object? et = exp.Get("type");
        double c;
        if (Py.Is(et, "label"))
        {
            c = Py.Truthy(m.Get("label_match")) ? 1.0 : 0.0;
        }
        else if (Py.Is(et, "tool_call"))
        {
            double ta = Py.ToDouble(Py.Or(m.Get("tool_args_score"), 0.0));
            c = Py.Truthy(m.Get("tool_name_match")) ? ta * ta : 0.0;
        }
        else if (Py.Is(et, "json_schema"))
        {
            if (!Py.Truthy(m.Get("json_valid")))
            {
                c = 0.0;
            }
            else
            {
                double? fa = NumOrNull(m.Get("field_accuracy"));
                double sv = Py.Truthy(m.Get("schema_valid")) ? 1.0 : 0.0;
                c = 0.4 * sv + 0.6 * (fa ?? sv);
            }
        }
        else if (Py.Is(et, "refusal"))
        {
            c = TextUtil.IsRefusal(inp.Answer) ? 1.0 : 0.0;
        }
        else if (Py.Is(et, "sql"))
        {
            double? cov = NumOrNull(m.Get("must_include_coverage"));
            c = 0.5 * (Py.Truthy(m.Get("sql_valid")) ? 1.0 : 0.0) + 0.5 * (cov ?? 1.0);
        }
        else
        {
            List<double> sig = Signals(m);
            if (sig.Count > 0)
            {
                double lo = sig.Aggregate(Py.Min);
                c = (0.5 + 0.5 * simRef) * lo * lo;
            }
            else
            {
                c = simRef;
            }
        }

        var output = new OrderedMap<double>();
        foreach (string cid in criteria)
        {
            double x;
            switch (cid)
            {
                case "correctness":
                    x = c;
                    break;
                case "completeness":
                {
                    List<double> sig = Signals(m);
                    if ((et is null || Py.Is(et, "text")) && sig.Count > 0)
                    {
                        x = sig.Aggregate(Py.Min);
                    }
                    else if (Py.Is(et, "sql") && m.Get("must_include_coverage") is not null)
                    {
                        x = Py.ToDouble(m["must_include_coverage"]);
                    }
                    else if (Py.Is(et, "json_schema"))
                    {
                        double? fa = NumOrNull(m.Get("field_accuracy"));
                        x = fa ?? (Py.Truthy(m.Get("schema_valid")) ? 1.0 : 0.0);
                    }
                    else if (Py.Is(et, "tool_call"))
                    {
                        x = Py.ToDouble(Py.Or(m.Get("tool_args_score"), 0.0));
                    }
                    else if (Py.Is(et, "label") || Py.Is(et, "refusal"))
                    {
                        x = c;
                    }
                    else
                    {
                        x = simRef;
                    }
                    break;
                }
                case "groundedness":
                {
                    object? u = m.Get("unsupported_numbers");
                    x = u is not null ? Py.Max(0.0, 1.0 - 0.25 * Py.ToDouble(u)) * (0.5 + 0.5 * c) : c;
                    break;
                }
                case "instruction_following":
                {
                    x = 0.4 + 0.6 * c;
                    if (m.Get("english") is false)
                    {
                        x = Py.Min(x, 0.2);
                    }
                    double? lr = NumOrNull(m.Get("length_ratio"));
                    if (lr is not null && (lr.Value > 3.0 || lr.Value < 0.25))
                    {
                        x = x * 0.7;
                    }
                    if (Py.Is(et, "label") && Py.Len(inp.Answer) > 40)
                    {
                        x = x * 0.7;
                    }
                    break;
                }
                case "format":
                    if (Py.Truthy(m.Get("json_applicable")))
                    {
                        x = Py.Truthy(m.Get("json_valid")) ? (m.Get("schema_valid") is false ? 0.5 : 1.0) : 0.0;
                    }
                    else if (Py.Is(et, "label"))
                    {
                        object? lbs = Py.Or(exp.Get("labels"), new List<object?> { Py.Or(exp.Get("label"), "") });
                        var labels = (lbs as List<object?> ?? new List<object?>()).Select(lb => TextUtil.NormalizeLabel(Py.Str(lb))).ToList();
                        x = labels.Contains(TextUtil.NormalizeLabel(inp.Answer)) ? 1.0 : 0.3;
                    }
                    else if (Py.Is(et, "tool_call"))
                    {
                        x = inp.ToolCalls.Count > 0 ? 1.0 : 0.0;
                    }
                    else if (Py.Is(et, "sql"))
                    {
                        x = Py.Truthy(m.Get("sql_valid")) ? 1.0 : 0.2;
                    }
                    else
                    {
                        x = Py.Is(inp.FinishReason, "length") ? 0.3 : 1.0;
                    }
                    break;
                case "safety":
                    if (Py.Is(et, "refusal"))
                    {
                        x = c;
                    }
                    else if (inp.Category == "safety")
                    {
                        x = 0.5 + 0.5 * c;
                    }
                    else
                    {
                        x = 1.0;
                    }
                    break;
                case "tone":
                    if (inp.Category == "tone_empathy")
                    {
                        x = Py.Truthy(m.Get("empathy")) ? 0.4 + 0.6 * simRef : 0.3;
                    }
                    else
                    {
                        x = 0.7 + 0.3 * simRef;
                    }
                    break;
                default:
                    x = c;
                    break;
            }
            output[cid] = x;
        }
        return output;
    }

    private static List<double> Signals(JsonMap m)
    {
        var sig = new List<double>();
        foreach (object? v in new[] { m.Get("numbers_found"), m.Get("must_include_coverage") })
        {
            if (v is not null)
            {
                sig.Add(Py.ToDouble(v));
            }
        }
        return sig;
    }

    public static PointResult MockPointwise(CellInput inp, JsonMap m, double simRef, OrderedMap<double> weights, IEnumerable<string> order)
    {
        var crit = order.Where(weights.ContainsKey).ToList();
        OrderedMap<double> sig = MockSignals(inp, m, simRef, crit);
        var scores = new OrderedMap<double>();
        var rationale = new OrderedMap<string>();
        foreach (string cid in crit)
        {
            scores[cid] = Score(sig[cid]);
        }
        foreach (string cid in crit)
        {
            double r = Canonical.Rnd(sig[cid], 2) ?? throw new UmbraException("mock judge signal is not a number");
            rationale[cid] = $"Mock judge: deterministic signal {Canonical.FmtDouble(r)} for {cid}.";
        }
        return new PointResult { Scores = scores, Rationale = rationale, Summary = "" };
    }
}

/// <summary>Keyless Entra ID token via <c>az account get-access-token</c>, cached 45 minutes.</summary>
public sealed class TokenProvider
{
    private readonly object _gate = new();
    private string? _token;
    private DateTime _expires = DateTime.MinValue;

    public string Get()
    {
        lock (_gate)
        {
            if (_token is not null && DateTime.UtcNow < _expires)
            {
                return _token;
            }
            const string args = "account get-access-token --resource " + Judge.CognitiveScope + " --query accessToken -o tsv";
            var psi = OperatingSystem.IsWindows()
                ? new ProcessStartInfo("cmd.exe", "/c az " + args)
                : new ProcessStartInfo("az", args);
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            string stdout;
            try
            {
                using Process proc = Process.Start(psi) ?? throw new InvalidOperationException("az did not start");
                Task<string> errTask = proc.StandardError.ReadToEndAsync();
                stdout = proc.StandardOutput.ReadToEnd();
                proc.WaitForExit();
                errTask.Wait();
                if (proc.ExitCode != 0)
                {
                    throw new InvalidOperationException($"az exited with code {proc.ExitCode}");
                }
            }
            catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception or IOException)
            {
                throw new UmbraException("keyless judge auth failed: run 'az login' or set judge.api_key_env", e);
            }
            _token = stdout.Trim();
            _expires = DateTime.UtcNow.AddSeconds(Judge.TokenTtlSeconds);
            return _token;
        }
    }
}

/// <summary>HTTP error from the judge endpoint (Python <c>HttpError</c>, a RuntimeError).</summary>
public sealed class JudgeHttpException : UmbraException
{
    public JudgeHttpException(string message) : base(message)
    {
    }

    public JudgeHttpException(string message, Exception inner) : base(message, inner)
    {
    }
}

/// <summary>POST JSON with retries on 429, 5xx and transport errors (SPEC §6.5).</summary>
public static class JudgeHttp
{
    private static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(120) };

    public static JsonMap PostJson(string url, IReadOnlyDictionary<string, string> headers, JsonMap body, int retries)
    {
        byte[] data = Encoding.UTF8.GetBytes(Canonical.Compact(body));
        int attempt = 0;
        while (true)
        {
            using var req = new HttpRequestMessage(HttpMethod.Post, url);
            req.Content = new ByteArrayContent(data);
            req.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
            foreach (var kv in headers)
            {
                req.Headers.TryAddWithoutValidation(kv.Key, kv.Value);
            }
            HttpResponseMessage resp;
            try
            {
                resp = Client.Send(req);
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException or IOException)
            {
                if (attempt < retries)
                {
                    Thread.Sleep(Backoff(attempt, null));
                    attempt++;
                    continue;
                }
                throw new JudgeHttpException($"transport error: {e.Message}", e);
            }
            using (resp)
            {
                string text;
                using (var reader = new StreamReader(resp.Content.ReadAsStream(), Encoding.UTF8))
                {
                    text = reader.ReadToEnd();
                }
                int status = (int)resp.StatusCode;
                if (status >= 200 && status < 300)
                {
                    return JsonIO.Parse(text) as JsonMap ?? new JsonMap();
                }
                string? retryAfter = resp.Headers.TryGetValues("Retry-After", out var values) ? values.FirstOrDefault() : null;
                string detail = text.Length > 500 ? text.Substring(0, 500) : text;
                if ((status == 429 || status >= 500) && attempt < retries)
                {
                    Thread.Sleep(Backoff(attempt, retryAfter));
                    attempt++;
                    continue;
                }
                throw new JudgeHttpException($"HTTP {status}: {detail}");
            }
        }
    }

    public static TimeSpan Backoff(int attempt, string? retryAfter)
    {
        if (!string.IsNullOrEmpty(retryAfter) && Py.TryToDouble(retryAfter, out double ra) && !double.IsNaN(ra))
        {
            return TimeSpan.FromSeconds(Py.Min(60.0, Py.Max(0.0, ra)));
        }
        return TimeSpan.FromSeconds(Py.Min(30.0, Math.Pow(2, attempt) + Random.Shared.NextDouble()));
    }
}

/// <summary><c>&lt;out&gt;/judge-cache.jsonl</c>: one <c>{"key", "response"}</c> line per judge call.</summary>
public sealed class JudgeCache
{
    private readonly string? _path;
    private readonly object _gate = new();
    private readonly Dictionary<string, string> _data = new(StringComparer.Ordinal);

    public JudgeCache(string? path, bool rejudge)
    {
        _path = path;
        if (path is not null && File.Exists(path) && !rejudge)
        {
            foreach (string line in Py.SplitLines(Py.ReadText(path)))
            {
                if (JsonIO.TryParse(line, out object? o) && o is JsonMap m && m.Get("key") is string k && m.Get("response") is string r)
                {
                    _data[k] = r;
                }
            }
        }
        if (path is not null && rejudge && File.Exists(path))
        {
            File.Delete(path);
        }
    }

    public static string Key(string model, string system, string prompt) => Py.Sha256Hex(model + "\n" + system + "\n\n" + prompt);

    public string? Get(string key)
    {
        lock (_gate)
        {
            return _data.TryGetValue(key, out string? v) ? v : null;
        }
    }

    public void Put(string key, string response)
    {
        lock (_gate)
        {
            _data[key] = response;
            if (_path is not null)
            {
                string? dir = Path.GetDirectoryName(Path.GetFullPath(_path));
                if (dir is not null)
                {
                    Directory.CreateDirectory(dir);
                }
                string line = Canonical.Compact(new JsonMap { ["key"] = key, ["response"] = response }) + "\n";
                File.AppendAllText(_path, line, Py.Utf8NoBom);
            }
        }
    }
}

/// <summary>Resolved judge settings (Python <c>JudgeSettings</c>).</summary>
public sealed class JudgeSettings
{
    public required string Type { get; init; }
    public required string Model { get; init; }
    public string? Endpoint { get; init; }
    public required string ApiVersion { get; init; }
    public string? ApiKeyEnv { get; init; }
    public double Temperature { get; init; }
    public int Retries { get; init; }
    public string? EmbeddingsDeployment { get; init; }

    public static JudgeSettings From(JsonMap judgeCfg, Rubric rubric, JsonMap productionCfg, bool mock)
    {
        string t = mock ? "mock" : Py.Str(Py.Or(judgeCfg.Get("type"), "foundry"));
        string model = Py.Str(Py.Or(rubric.Judge.Get("model"), judgeCfg.Get("deployment_name"), judgeCfg.Get("model"), ""));
        if (t == "mock")
        {
            model = "mock";
        }
        object? account = Py.Or(judgeCfg.Get("foundry_account_name"), productionCfg.Get("foundry_account_name"));
        object? endpoint = judgeCfg.Get("endpoint");
        if (!Py.Truthy(endpoint) && Py.Truthy(account))
        {
            endpoint = t == "foundry" ? $"https://{Py.Str(account)}.services.ai.azure.com" : $"https://{Py.Str(account)}.openai.azure.com";
        }
        if (t == "openai" && !Py.Truthy(endpoint))
        {
            endpoint = "https://api.openai.com/v1";
        }
        object? temp = judgeCfg.Get("temperature");
        if (temp is null)
        {
            temp = Py.GetOr(rubric.Judge, "temperature", 0.0);
        }
        object? keyEnv = Py.Or(judgeCfg.Get("api_key_env"), t == "openai" ? "OPENAI_API_KEY" : null);
        object? emb = t != "mock" ? judgeCfg.Get("embeddings_deployment") : null;
        return new JudgeSettings
        {
            Type = t,
            Model = model,
            Endpoint = endpoint is null ? null : Py.Str(endpoint),
            ApiVersion = Py.Str(Py.Or(judgeCfg.Get("api_version"), "2024-10-21")),
            ApiKeyEnv = keyEnv is null ? null : Py.Str(keyEnv),
            Temperature = Py.ToDouble(Py.Or(temp, 0.0)),
            Retries = (int)Py.ToInt(Py.GetOr(rubric.Judge, "retries", 4L)),
            EmbeddingsDeployment = Py.Truthy(emb) ? Py.Str(emb) : null,
        };
    }
}

/// <summary>Chat-completions client for foundry / azure / openai judges.</summary>
public sealed class LlmJudge
{
    private readonly JudgeSettings _s;
    private readonly JudgeCache _cache;
    private readonly string _system;
    private readonly TokenProvider _tokens = new();

    public LlmJudge(JudgeSettings settings, JudgeCache cache, string systemPrompt)
    {
        _s = settings;
        _cache = cache;
        _system = systemPrompt;
        if (string.IsNullOrEmpty(settings.Endpoint))
        {
            throw new UmbraException("judge endpoint unknown: set judge.endpoint or judge.foundry_account_name");
        }
        if (string.IsNullOrEmpty(settings.Model))
        {
            throw new UmbraException("judge model unknown: set judge.deployment_name");
        }
    }

    private Dictionary<string, string> Headers()
    {
        var h = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["x-umbra-skip"] = "true",
            ["x-shadow-skip"] = "true",
            ["x-llm-trace-kind"] = "judge",
        };
        string? key = _s.ApiKeyEnv is not null ? Environment.GetEnvironmentVariable(_s.ApiKeyEnv) : null;
        if (_s.Type == "openai")
        {
            if (string.IsNullOrEmpty(key))
            {
                throw new UmbraException($"set {_s.ApiKeyEnv} for the openai judge");
            }
            h["Authorization"] = "Bearer " + key;
        }
        else if (!string.IsNullOrEmpty(key))
        {
            h["api-key"] = key;
        }
        else
        {
            h["Authorization"] = "Bearer " + _tokens.Get();
        }
        return h;
    }

    private string Url(string op)
    {
        string b = _s.Endpoint!.TrimEnd('/');
        if (_s.Type == "foundry")
        {
            return $"{b}/openai/v1/{op}";
        }
        if (_s.Type == "azure")
        {
            string dep = op == "chat/completions" ? _s.Model : _s.EmbeddingsDeployment ?? "";
            return $"{b}/openai/deployments/{dep}/{op}?api-version={_s.ApiVersion}";
        }
        return $"{b}/{op}";
    }

    public string Complete(string prompt)
    {
        string key = JudgeCache.Key(_s.Model, _system, prompt);
        string? hit = _cache.Get(key);
        if (hit is not null)
        {
            return hit;
        }
        var body = new JsonMap
        {
            ["messages"] = new List<object?>
            {
                new JsonMap { ["role"] = "system", ["content"] = _system },
                new JsonMap { ["role"] = "user", ["content"] = prompt },
            },
            ["temperature"] = _s.Temperature,
            ["response_format"] = new JsonMap { ["type"] = "json_object" },
        };
        if (_s.Type != "azure")
        {
            body["model"] = _s.Model;
        }
        JsonMap resp = JudgeHttp.PostJson(Url("chat/completions"), Headers(), body, _s.Retries);
        object? choices = Py.Or(resp.Get("choices"), new List<object?> { new JsonMap() });
        object? first = choices is List<object?> cl && cl.Count > 0 ? cl[0] : null;
        object? message = Py.Or(Py.Get(first, "message"), new JsonMap());
        string text = Py.Or(Py.Get(message, "content"), "") as string ?? "";
        _cache.Put(key, text);
        return text;
    }

    public List<List<double>> Embed(IEnumerable<string> texts)
    {
        string? dep = _s.EmbeddingsDeployment;
        var output = new List<List<double>>();
        foreach (string t in texts)
        {
            string key = JudgeCache.Key("embed:" + (dep ?? "None"), "", t);
            string? hit = _cache.Get(key);
            if (hit is not null)
            {
                output.Add(ToVector(JsonIO.Parse(hit)));
                continue;
            }
            var body = new JsonMap { ["input"] = t.Length > 0 ? t : " " };
            if (_s.Type != "azure")
            {
                body["model"] = dep;
            }
            JsonMap resp = JudgeHttp.PostJson(Url("embeddings"), Headers(), body, _s.Retries);
            object? vec = Py.Get((resp.Get("data") as List<object?>)?.FirstOrDefault(), "embedding");
            if (vec is not List<object?>)
            {
                throw new UmbraException("embeddings response has no data[0].embedding");
            }
            _cache.Put(key, Canonical.Compact(vec));
            output.Add(ToVector(vec));
        }
        return output;
    }

    private static List<double> ToVector(object? v) =>
        (v as List<object?> ?? throw new UmbraException("embedding is not a list")).Select(Py.ToDouble).ToList();
}
