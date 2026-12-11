namespace Umbra.Evaluator;

/// <summary>One normalised capture record (SPEC §3.3).</summary>
public sealed class Capture
{
    public required string CorrelationId { get; init; }
    public required string Role { get; init; }
    public required string ModelId { get; init; }
    public required string CaseId { get; init; }
    public long? Repetition { get; init; }
    public required string Timestamp { get; init; }
    public long Status { get; init; }
    public double? TotalMs { get; init; }
    public double? TtftMs { get; init; }
    public long? PromptTokens { get; init; }
    public long? CompletionTokens { get; init; }
    public long CachedTokens { get; init; }
    public JsonMap? Request { get; init; }
    public bool RequestTruncated { get; init; }
    public string? Content { get; init; }
    public required List<ToolCall> ToolCalls { get; init; }
    public object? FinishReason { get; init; }
    public string? Error { get; init; }
    public object? Model { get; init; }
    public int Seq { get; set; }

    public bool Ok => Status >= 200 && Status < 300;

    public bool Timeout => Status is 0 or 408 or 504;
}

/// <summary>One production call and every candidate response to it.</summary>
public sealed class CallGroup
{
    public CallGroup(string correlationId)
    {
        CorrelationId = correlationId;
    }

    public string CorrelationId { get; }

    public Capture? Production { get; set; }

    public OrderedMap<Capture> Candidates { get; } = new();

    public string CaseId
    {
        get
        {
            if (Production is not null && Production.CaseId.Length > 0)
            {
                return Production.CaseId;
            }
            foreach (var kv in Candidates)
            {
                if (kv.Value.CaseId.Length > 0)
                {
                    return kv.Value.CaseId;
                }
            }
            return "";
        }
    }

    public string Timestamp => Production?.Timestamp ?? "";
}

/// <summary>Pluggable remote capture sources (e.g. <c>blob://</c> from Umbra.Evaluator.Azure).</summary>
public static class CaptureSources
{
    private static readonly Dictionary<string, Func<string, IEnumerable<string>>> Sources = new(StringComparer.Ordinal);
    private static readonly object Gate = new();

    /// <summary>Register a reader for sources starting with <paramref name="prefix"/>; it yields file texts in order.</summary>
    public static void Register(string prefix, Func<string, IEnumerable<string>> reader)
    {
        lock (Gate)
        {
            Sources[prefix] = reader;
        }
    }

    public static Func<string, IEnumerable<string>>? Find(string source)
    {
        lock (Gate)
        {
            foreach (var kv in Sources)
            {
                if (source.StartsWith(kv.Key, StringComparison.Ordinal))
                {
                    return kv.Value;
                }
            }
        }
        return null;
    }
}

/// <summary>Capture loading and normalisation (SPEC §3.3–3.4, Python <c>loader.py</c>).</summary>
public static class Loader
{
    public static readonly string[] CaptureExts = { ".jsonl", ".ndjson", ".json" };

    private static double? Num(object? v)
    {
        if (v is null or bool)
        {
            return null;
        }
        return Py.TryToDouble(v, out double d) ? (double?)d : null;
    }

    private static long? Int(object? v)
    {
        if (v is null or bool)
        {
            return null;
        }
        return Py.TryToInt(v, out long l) ? (long?)l : null;
    }

    private static JsonMap? RequestOf(object? v)
    {
        if (v is JsonMap m)
        {
            return m;
        }
        if (v is string s && JsonIO.TryParse(s, out object? obj))
        {
            return obj as JsonMap;
        }
        return null;
    }

    /// <summary>Map one raw record to a Capture, or null when it must be ignored.</summary>
    public static Capture? NormalizeRecord(object? record)
    {
        if (record is not JsonMap r)
        {
            return null;
        }
        object? schema = Py.Or(r.Get("schema"), "");
        if (Py.Is(schema, "llm-trace/v1") || (r.ContainsKey("correlationId") && !r.ContainsKey("correlation_id")))
        {
            string kind = (Py.Or(r.Get("kind"), "") as string ?? Py.Str(r.Get("kind"))).ToLowerInvariant();
            string role;
            string modelId;
            if (kind is "primary" or "direct")
            {
                role = "production";
                modelId = "production";
            }
            else if (kind == "shadow")
            {
                role = "candidate";
                modelId = Py.Str(Py.Or(r.Get("alias"), r.Get("model"), "shadow"));
            }
            else
            {
                return null;
            }
            object? usage = Py.Or(r.Get("usage"), new JsonMap());
            object? details = Py.Or(Py.Get(usage, "prompt_tokens_details"), new JsonMap());
            long? status = Int(r.Get("statusCode"));
            return new Capture
            {
                CorrelationId = Py.Str(Py.Or(r.Get("correlationId"), r.Get("requestId"), "")),
                Role = role,
                ModelId = modelId,
                CaseId = Py.Str(Py.Or(r.Get("evalItemId"), "")),
                Repetition = Int(r.Get("repetition")),
                Timestamp = Py.Str(Py.Or(r.Get("timestamp"), "")),
                Status = status ?? 0,
                TotalMs = Num(r.Get("backendLatencyMs")),
                TtftMs = Num(r.Get("ttftMs")),
                PromptTokens = Int(Py.Get(usage, "prompt_tokens")),
                CompletionTokens = Int(Py.Get(usage, "completion_tokens")),
                CachedTokens = Int(Py.Get(details, "cached_tokens")) is long ct && ct != 0 ? ct : 0,
                Request = RequestOf(r.Get("request")),
                RequestTruncated = Py.Truthy(r.Get("requestTruncated")),
                Content = r.Get("content") as string,
                ToolCalls = TextUtil.NormalizeToolCalls(r.Get("toolCalls")),
                FinishReason = r.Get("finishReason"),
                Error = r.Get("error") as string,
                Model = Py.Or(r.Get("responseModel"), r.Get("model")),
            };
        }
        if (!Py.Is(schema, "umbra-capture/v1") && !Py.Is(schema, "umbra-request/v1"))
        {
            return null;
        }
        object? roleObj = Py.Or(r.Get("role"), "production");
        if (!Py.Is(roleObj, "production") && !Py.Is(roleObj, "candidate"))
        {
            return null;
        }
        string urole = (string)roleObj!;
        object? lat = Py.Or(r.Get("latency"), new JsonMap());
        object? u = Py.Or(r.Get("usage"), new JsonMap());
        object? det = Py.Or(Py.Get(u, "prompt_tokens_details"), new JsonMap());
        object? resp = Py.Or(r.Get("response"), new JsonMap());
        long? st = Int(r.Get("status"));
        string mid = Py.Str(Py.Or(r.Get("model_id"), urole == "production" ? "production" : ""));
        if (urole == "production")
        {
            mid = "production";
        }
        return new Capture
        {
            CorrelationId = Py.Str(Py.Or(r.Get("correlation_id"), "")),
            Role = urole,
            ModelId = mid,
            CaseId = Py.Str(Py.Or(r.Get("case_id"), "")),
            Repetition = Int(r.Get("repetition")),
            Timestamp = Py.Str(Py.Or(r.Get("timestamp"), "")),
            Status = st ?? 0,
            TotalMs = Num(Py.Get(lat, "total_ms")),
            TtftMs = Num(Py.Get(lat, "ttft_ms")),
            PromptTokens = Int(Py.Get(u, "prompt_tokens")),
            CompletionTokens = Int(Py.Get(u, "completion_tokens")),
            CachedTokens = Int(Py.Get(det, "cached_tokens")) is long ct2 && ct2 != 0 ? ct2 : 0,
            Request = RequestOf(r.Get("request")),
            RequestTruncated = Py.Truthy(r.Get("request_truncated")),
            Content = Py.Get(resp, "content") as string,
            ToolCalls = TextUtil.NormalizeToolCalls(Py.Get(resp, "tool_calls")),
            FinishReason = Py.Get(resp, "finish_reason"),
            Error = r.Get("error") as string,
            Model = Py.Or(Py.Get(resp, "model"), r.Get("model")),
        };
    }

    // ------------------------------------------------------------------ sources
    /// <summary>Records of one capture file text: a JSON array, else JSON Lines (unparsable lines skipped).</summary>
    public static IEnumerable<JsonMap> ParseText(string text)
    {
        string s = text.TrimStart('\uFEFF');
        string stripped = Py.Strip(s);
        if (stripped.StartsWith('['))
        {
            if (JsonIO.TryParse(stripped, out object? arr) && arr is List<object?> items)
            {
                foreach (object? o in items)
                {
                    if (o is JsonMap m)
                    {
                        yield return m;
                    }
                }
                yield break;
            }
        }
        foreach (string raw in Py.SplitLines(s))
        {
            string line = Py.Strip(raw);
            if (line.Length == 0)
            {
                continue;
            }
            if (JsonIO.TryParse(line, out object? o) && o is JsonMap m)
            {
                yield return m;
            }
        }
    }

    /// <summary>Python <c>PurePath.suffix</c>.</summary>
    internal static string Suffix(string fileName)
    {
        int i = fileName.LastIndexOf('.');
        if (i <= 0 || i == fileName.Length - 1)
        {
            return "";
        }
        if (fileName.TrimStart('.').Length == 0)
        {
            return "";
        }
        return fileName.Substring(i);
    }

    public static List<string> Files(string path)
    {
        if (File.Exists(path))
        {
            return new List<string> { path };
        }
        var files = Directory.EnumerateFiles(path, "*", SearchOption.AllDirectories)
            .Where(f => CaptureExts.Contains(Suffix(System.IO.Path.GetFileName(f)).ToLowerInvariant()))
            .Select(f => (Full: f, Rel: System.IO.Path.GetRelativePath(path, f).Replace('\\', '/')))
            .ToList();
        files.Sort((a, b) => CodePointComparer.Instance.Compare(a.Rel, b.Rel));
        return files.Select(f => f.Full).ToList();
    }

    public static IEnumerable<JsonMap> IterRaw(string source)
    {
        if (source.StartsWith("blob://", StringComparison.Ordinal) || source.StartsWith("cosmos://", StringComparison.Ordinal))
        {
            Func<string, IEnumerable<string>>? reader = CaptureSources.Find(source);
            if (reader is null)
            {
                throw new UmbraException(source.StartsWith("blob://", StringComparison.Ordinal)
                    ? "blob:// input needs the Umbra.Evaluator.Azure assembly (BlobCaptureSource.Register())"
                    : "cosmos:// input is not supported by the .NET evaluator; export the container to JSON Lines or use the Python evaluator");
            }
            return reader(source).SelectMany(ParseText);
        }
        if (!File.Exists(source) && !Directory.Exists(source))
        {
            throw new FileNotFoundException($"input not found: {source}", source);
        }
        return Files(source).SelectMany(f => ParseText(Py.ReadText(f)));
    }

    // ------------------------------------------------------------------ grouping
    private static Capture Better(Capture old, Capture nw) => old.Ok && !nw.Ok ? old : nw;

    public static (OrderedMap<CallGroup> Groups, int Ignored) GroupCaptures(IEnumerable<JsonMap> records)
    {
        var groups = new OrderedMap<CallGroup>();
        int ignored = 0;
        int seq = 0;
        foreach (JsonMap raw in records)
        {
            int current = seq++;
            Capture? c = NormalizeRecord(raw);
            if (c is null || c.CorrelationId.Length == 0)
            {
                ignored++;
                continue;
            }
            c.Seq = current;
            if (!groups.TryGetValue(c.CorrelationId, out CallGroup g))
            {
                g = new CallGroup(c.CorrelationId);
                groups[c.CorrelationId] = g;
            }
            if (c.Role == "production")
            {
                g.Production = g.Production is null ? c : Better(g.Production, c);
            }
            else
            {
                g.Candidates[c.ModelId] = g.Candidates.TryGetValue(c.ModelId, out Capture old) ? Better(old, c) : c;
            }
        }
        return (groups, ignored);
    }

    public static string OrganicCaseId(JsonMap? request, string correlationId)
    {
        string text = LastUserText(request);
        string basis = text.Length > 0 ? text : correlationId;
        return "organic:" + Py.Sha256Hex(basis).Substring(0, 12);
    }

    public static string MessageText(object? content)
    {
        switch (content)
        {
            case null:
                return "";
            case string s:
                return s;
            case List<object?> list:
            {
                var parts = new List<string>();
                foreach (object? p in list)
                {
                    if (p is JsonMap pm && pm.Get("text") is string t)
                    {
                        parts.Add(t);
                    }
                    else if (p is string ps)
                    {
                        parts.Add(ps);
                    }
                }
                return string.Join("\n", parts);
            }
            default:
                return Py.Str(content);
        }
    }

    public static string LastUserText(JsonMap? request)
    {
        if (!Py.Truthy(request))
        {
            return "";
        }
        if (Py.Or(request!.Get("messages"), new List<object?>()) is List<object?> messages)
        {
            for (int i = messages.Count - 1; i >= 0; i--)
            {
                if (messages[i] is JsonMap m && Py.Is(m.Get("role"), "user"))
                {
                    return MessageText(m.Get("content"));
                }
            }
        }
        return "";
    }
}
