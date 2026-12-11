namespace Umbra.Evaluator.Tests;

/// <summary>Mirrors evaluator/python/tests/test_loader.py (input formats and organic traffic without a dataset).</summary>
public class LoaderTests
{
    private static JsonMap Trace(string kind, string corr, string? alias = null, string content = "Hello there, your plan costs EUR 10.",
        long status = 200, double ms = 500.0, List<object?>? tools = null)
    {
        var r = new JsonMap
        {
            ["schema"] = "llm-trace/v1",
            ["kind"] = kind,
            ["correlationId"] = corr,
            ["requestId"] = corr + "-r",
            ["statusCode"] = status,
            ["backendLatencyMs"] = ms,
            ["timestamp"] = "2026-12-01T10:00:00Z",
            ["content"] = content,
            ["finishReason"] = "stop",
            ["usage"] = TestPaths.J("{\"prompt_tokens\": 100, \"completion_tokens\": 20, \"prompt_tokens_details\": {\"cached_tokens\": 40}}"),
        };
        if (alias is not null)
        {
            r["alias"] = alias;
        }
        if (kind == "primary")
        {
            var req = new JsonMap
            {
                ["messages"] = new List<object?> { new JsonMap { ["role"] = "user", ["content"] = "How much is my plan? " + corr[^1] } },
            };
            r["request"] = Canonical.Compact(req);
        }
        if (tools is not null)
        {
            r["toolCalls"] = tools;
        }
        return r;
    }

    [Fact]
    public void LlmTraceMapping()
    {
        Capture? c = Loader.NormalizeRecord(Trace("shadow", "c1", alias: "fw-llama",
            tools: TestPaths.L("[{\"function\": {\"name\": \"f\", \"arguments\": \"{\\\"a\\\":1}\"}}]")));
        Assert.NotNull(c);
        Assert.Equal(("candidate", "fw-llama", 200L, (double?)500.0, 40L), (c!.Role, c.ModelId, c.Status, c.TotalMs, c.CachedTokens));
        Assert.Single(c.ToolCalls);
        Assert.Equal("f", c.ToolCalls[0].Name);
        Assert.Equal("{\"a\":1}", Canonical.Compact(c.ToolCalls[0].Arguments));
        Capture? p = Loader.NormalizeRecord(Trace("primary", "c1"));
        Assert.NotNull(p);
        Assert.Equal(("production", "production"), (p!.Role, p.ModelId));
        Assert.NotNull(p.Request);
        Assert.Null(Loader.NormalizeRecord(TestPaths.J("{\"schema\": \"llm-trace/v1\", \"kind\": \"judge\", \"correlationId\": \"x\"}")));
    }

    [Fact]
    public void UmbraRequestAndDuplicates()
    {
        JsonMap b = TestPaths.J("{\"schema\": \"umbra-request/v1\", \"role\": \"candidate\", \"correlation_id\": \"c9\", \"model_id\": \"m\", \"status\": 200, \"response\": {\"content\": \"ok\"}}");
        JsonMap failed = b.Clone();
        failed["status"] = 500L;
        var (groups, ignored) = Loader.GroupCaptures(new[] { b, failed, TestPaths.J("{\"foo\": 1}") });
        Assert.Equal(1, ignored);
        Assert.Equal(200L, groups["c9"].Candidates["m"].Status);
    }

    [Fact]
    public void ParseTextArrayAndLines()
    {
        Assert.Equal(2, Loader.ParseText("\uFEFF [{\"a\": 1}, 2, {\"b\": 2}]").Count());
        Assert.Equal(2, Loader.ParseText("{\"a\": 1}\r\nnot json\n\n{\"b\": 2}\n[1]").Count());
    }

    [Fact]
    public void TimestampParsing()
    {
        Assert.Equal(1796083242123L, Engine.ParseTsMs("2026-12-01T00:00:42.123Z"));
        Assert.Equal(1796083242123L, Engine.ParseTsMs("2026-12-01T01:00:42.123456+01:00"));
        Assert.Equal(1796083200000L, Engine.ParseTsMs("2026-12-01"));
        Assert.Null(Engine.ParseTsMs("not a date"));
        Assert.Null(Engine.ParseTsMs(""));
        Assert.Equal("run-20261211-090000", Engine.DefaultRunId("2026-12-11T09:00:00Z"));
    }

    [Fact]
    public void OrganicRun()
    {
        string outDir = TestPaths.Scratch("organic");
        var lines = new List<string>();
        for (int i = 0; i < 4; i++)
        {
            string corr = $"corr-{i}";
            lines.Add(Canonical.Compact(Trace("primary", corr, ms: 900.0)));
            lines.Add(Canonical.Compact(Trace("shadow", corr, alias: "foundry-mini", ms: 400.0,
                content: i % 2 == 1 ? "Your plan costs EUR 10." : "Your plan costs EUR 99.", status: i > 0 ? 200 : 429)));
        }
        string input = Path.Combine(outDir, "traces.jsonl");
        File.WriteAllText(input, string.Join("\n", lines) + "\n");
        UmbraConfig cfg = ConfigLoader.LoadConfig(TestPaths.Config);
        JsonMap doc = new Engine(cfg, new RunOptions { Input = input, Out = outDir, RunId = "organic", MockJudge = true, Log = _ => { } }).Run();
        Assert.Equal("organic", ((JsonMap)doc["dataset"]!)["name"]);
        var cases = ((List<object?>)doc["cases"]!).Cast<JsonMap>().ToList();
        Assert.All(cases, c => Assert.Equal("organic", c["category"]));
        Assert.Equal("fallback", ((JsonMap)doc["monthly_requests"]!)["method"]);
        var models = ((List<object?>)doc["models"]!).Cast<JsonMap>().ToList();
        JsonMap mini = models.Single(m => Py.Is(m["id"], "foundry-mini"));
        Assert.Equal(4L, mini["calls"]);
        Assert.Equal(0.25, mini["error_rate"]);
        Assert.True((long)mini["losses"]! >= 1);
        Assert.Equal(1.0, models[0]["pass_rate"]);
        Assert.Contains(((List<object?>)doc["warnings"]!).Select(Py.Str), w => w.Contains("no captures"));
    }
}
