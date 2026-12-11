namespace Umbra.Evaluator;

/// <summary>Dataset loading and expected-answer rendering (SPEC §3.5, Python <c>dataset.py</c>).</summary>
public static class Dataset
{
    public static readonly string[] ExpectedTypes = { "text", "json_schema", "label", "tool_call", "refusal", "sql" };

    /// <summary>Cases keyed by id, in file order (a repeated id keeps its first position, last value wins).</summary>
    public static OrderedMap<JsonMap> Load(string path)
    {
        var cases = new OrderedMap<JsonMap>();
        foreach (string raw in Py.SplitLines(Py.ReadText(path).TrimStart('\uFEFF')))
        {
            string line = Py.Strip(raw);
            if (line.Length == 0)
            {
                continue;
            }
            object? c = JsonIO.Parse(line);
            if (c is JsonMap m && Py.Truthy(m.Get("id")))
            {
                cases[Py.Str(m["id"])] = m;
            }
        }
        return cases;
    }

    /// <summary>Expected answer rendered as plain text (SPEC §3.5).</summary>
    public static string? ExpectedText(JsonMap? expected)
    {
        if (!Py.Truthy(expected))
        {
            return null;
        }
        object? t = expected!.Get("type");
        if (Py.Is(t, "json_schema"))
        {
            object? ans = expected.Get("answer");
            return ans is not null ? Canonical.Compact(ans) : null;
        }
        if (Py.Is(t, "label"))
        {
            return Py.Str(Py.Or(expected.Get("label"), ""));
        }
        if (Py.Is(t, "tool_call"))
        {
            return $"TOOL CALL {Py.Str(expected.Get("name"))}({Canonical.Compact(Py.Or(expected.Get("arguments"), new JsonMap()))})";
        }
        object? a = expected.Get("answer");
        if (a is null)
        {
            return null;
        }
        return a as string ?? Canonical.Compact(a);
    }

    public static string? ExpectedSummary(JsonMap? expected)
    {
        if (!Py.Truthy(expected))
        {
            return null;
        }
        object? t = expected!.Get("type");
        string body = ExpectedText(expected) ?? "";
        if (Py.Is(t, "refusal"))
        {
            return "[refusal] " + body;
        }
        if (Py.Is(t, "label"))
        {
            return "[label] " + body;
        }
        if (Py.Is(t, "json_schema"))
        {
            return "[json_schema] " + body;
        }
        if (Py.Is(t, "sql"))
        {
            return "[sql] " + body;
        }
        return body;
    }

    public static JsonMap RequestFromCase(JsonMap c)
    {
        var req = new JsonMap { ["messages"] = Py.Or(c.Get("messages"), new List<object?>()) };
        foreach (string k in new[] { "tools", "response_format", "max_tokens" })
        {
            if (c.Get(k) is not null)
            {
                req[k] = c[k];
            }
        }
        return req;
    }
}
