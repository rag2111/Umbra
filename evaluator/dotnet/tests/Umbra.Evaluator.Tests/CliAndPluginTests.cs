using Umbra.Evaluator.Cli;

namespace Umbra.Evaluator.Tests;

/// <summary>A test metric loaded through the same path/to/Assembly.dll:Type mechanism as real plugins.</summary>
public sealed class AnswerLengthMetric : IUmbraMetric
{
    public string Id => "answer_length";

    public IDictionary<string, object?> Compute(MetricContext ctx) => new Dictionary<string, object?>
    {
        ["chars"] = ctx.Answer.Length,
        ["ratio"] = 2.0 / 3.0,
        ["model"] = ctx.ModelId,
        ["list"] = new List<int> { 1, 2 },
    };
}

/// <summary>A plugin that always throws.</summary>
public sealed class BrokenMetric : IUmbraMetric
{
    public string Id => "broken";

    public IDictionary<string, object?> Compute(MetricContext ctx) => throw new InvalidOperationException("boom");
}

public class CliAndPluginTests
{
    [Fact]
    public void RenderContract()
    {
        string tpl = "<img src=\"" + Output.LogoPlaceholder + "\"><script type=\"application/json\">" + Output.JsonPlaceholder + "</script>";
        string html = Output.RenderHtml(tpl, "{\"a\": \"</script><!--x\"}\n", "data:image/png;base64,AA==");
        Assert.Equal("<img src=\"data:image/png;base64,AA==\"><script type=\"application/json\">{\"a\": \"<\\/script><\\u0021--x\"}</script>", html);
        Assert.Equal("</script><!--x", ((JsonMap)JsonIO.Parse("{\"a\": \"<\\/script><\\u0021--x\"}")!)["a"]);
        Assert.Throws<UmbraException>(() => Output.RenderHtml("no placeholder", "{}\n", ""));
    }

    [Fact]
    public void ArgParserFlagsAndPrefixes()
    {
        ParsedArgs? a = ArgParser.Parse(new[]
        {
            "run", "--input", "x.jsonl", "--mock", "--monthly-requests=42", "--plugin", "a.dll:A", "--plugin", "b.dll:B", "--limit", "-1",
        }, TextWriter.Null);
        Assert.NotNull(a);
        Assert.Equal("run", a!.Command);
        Assert.Equal("x.jsonl", a.Get("--input"));
        Assert.True(a.Flag("--mock-judge"));
        Assert.Equal("42", a.Get("--monthly-requests"));
        Assert.Equal(new[] { "a.dll:A", "b.dll:B" }, a.GetList("--plugin"));
        Assert.Equal(-1, a.GetInt("--limit"));
        Assert.Equal("config/umbra.config.yaml", a.Get("--config"));
        Assert.Throws<UsageException>(() => ArgParser.Parse(new[] { "run" }, TextWriter.Null));
        Assert.Throws<UsageException>(() => ArgParser.Parse(new[] { "run", "--input", "x", "--workers", "abc" }, TextWriter.Null));
        Assert.Throws<UsageException>(() => ArgParser.Parse(new[] { "run", "--input", "x", "--no" }, TextWriter.Null));
        Assert.Throws<UsageException>(() => ArgParser.Parse(new[] { "bogus" }, TextWriter.Null));
        var stdout = new StringWriter();
        Assert.Null(ArgParser.Parse(new[] { "--version" }, stdout));
        Assert.Equal("umbra-evaluator 1.0.0", stdout.ToString().Trim());
    }

    [Fact]
    public void CliUsageErrorExitsTwo()
    {
        var stderr = new StringWriter();
        Assert.Equal(2, CliApp.Run(new[] { "validate" }, TextWriter.Null, stderr));
        Assert.Contains("the following arguments are required: --results", stderr.ToString());
        Assert.Equal(2, CliApp.Run(new[] { "validate", "--results", Path.Combine(TestPaths.Scratch("cli-missing"), "nope.json") }, TextWriter.Null, new StringWriter()));
    }

    [Fact]
    public void ValidateGoldenResults()
    {
        var stdout = new StringWriter();
        int rc = CliApp.Run(new[] { "validate", "--results", Path.Combine(TestPaths.Golden, "results.json"), "--schema", TestPaths.ResultsSchema },
            stdout, new StringWriter());
        Assert.Equal(0, rc);
        Assert.StartsWith("ok: ", stdout.ToString());
    }

    [Fact]
    public void PluginSpecLoadsFromAssemblyPath()
    {
        string asm = typeof(AnswerLengthMetric).Assembly.Location;
        IUmbraMetric p = PluginLoader.LoadSpec(asm + ":" + typeof(AnswerLengthMetric).FullName);
        Assert.Equal("answer_length", p.Id);
        Assert.Throws<UmbraException>(() => PluginLoader.LoadSpec("missing"));
        Assert.Throws<UmbraException>(() => PluginLoader.LoadSpec("x.py:Metric"));
    }

    [Fact]
    public void PluginResultsAreCleanedAndSorted()
    {
        List<IUmbraMetric> plugins = PluginLoader.LoadPlugins(Array.Empty<string>(), new IUmbraMetric[] { new BrokenMetric(), new AnswerLengthMetric() });
        Assert.Equal(new[] { "answer_length", "broken" }, plugins.Select(p => p.Id).ToArray());
        var ctx = new MetricContext
        {
            CaseId = "c",
            Category = "rag_qa",
            CorrelationId = "corr",
            Repetition = 0,
            ModelId = "production",
            Role = "production",
            Status = 200,
            Ok = true,
            Answer = "hello",
            ToolCalls = new List<ToolCall>(),
        };
        JsonMap custom = PluginLoader.RunPlugins(plugins, ctx);
        Assert.Equal(
            "{\"answer_length\":{\"chars\":5,\"list\":\"System.Collections.Generic.List`1[System.Int32]\",\"model\":\"production\",\"ratio\":0.6667}," +
            "\"broken\":{\"error\":\"InvalidOperationException: boom\"}}",
            Canonical.Compact(custom));
    }

    [Fact]
    public void RunWithPluginOnGoldenSubset()
    {
        string outDir = TestPaths.Scratch("plugin-run");
        UmbraConfig cfg = ConfigLoader.LoadConfig(TestPaths.Config);
        var opts = new RunOptions
        {
            Input = Path.Combine(TestPaths.Golden, "captures-seed42-r2.jsonl"),
            Out = outDir,
            RunId = "plugin",
            MockJudge = true,
            Limit = 3,
            MonthlyRequests = 1000,
            Plugins = new List<string> { typeof(AnswerLengthMetric).Assembly.Location + ":" + typeof(AnswerLengthMetric).FullName },
            Log = _ => { },
        };
        JsonMap doc = new Engine(cfg, opts).Run();
        Assert.Equal("[\"answer_length\"]", Canonical.Compact(((JsonMap)doc["config_summary"]!)["plugins"]));
        Assert.Equal(3L, ((JsonMap)doc["dataset"]!)["cases"]);
        JsonMap firstCase = (JsonMap)((List<object?>)doc["cases"]!)[0]!;
        JsonMap call = (JsonMap)((List<object?>)firstCase["calls"]!)[0]!;
        JsonMap custom = (JsonMap)((JsonMap)((JsonMap)call["production"]!)["metrics"]!)["custom"]!;
        Assert.True(custom.ContainsKey("answer_length"));
    }
}
