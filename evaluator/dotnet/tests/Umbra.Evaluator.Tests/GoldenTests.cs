using System.Text.RegularExpressions;

namespace Umbra.Evaluator.Tests;

/// <summary>
/// Parity with the Python reference on golden data: the captures of `umbra_emulator dry-run --seed 42 --repeat 2`
/// evaluated with `--mock-judge --run-id sample-dry-run --monthly-requests 4000000` and
/// UMBRA_FIXED_NOW=2026-12-11T09:00:00Z must give docs/sample-results.json (golden/results.json), results.csv and
/// docs/sample-scoreboard.html byte for byte, except the "tool" object.
/// </summary>
public class GoldenTests
{
    private const string FixedNow = "2026-12-11T09:00:00Z";

    private static readonly Regex ToolBlock = new(
        "\"tool\": \\{\\n    \"language\": \"[^\"]*\",\\n    \"name\": \"umbra-evaluator\",\\n    \"version\": \"[^\"]*\"\\n  \\}",
        RegexOptions.CultureInvariant);

    private static string NormaliseTool(string text) =>
        ToolBlock.Replace(text, "\"tool\": {\n    \"language\": \"X\",\n    \"name\": \"umbra-evaluator\",\n    \"version\": \"X\"\n  }");

    private static (string Dir, JsonMap Doc, string Json) RunGolden(string name)
    {
        string outDir = TestPaths.Scratch(name);
        UmbraConfig cfg = ConfigLoader.LoadConfig(TestPaths.Config);
        var opts = new RunOptions
        {
            Input = Path.Combine(TestPaths.Golden, "captures-seed42-r2.jsonl"),
            Out = outDir,
            RunId = "sample-dry-run",
            MockJudge = true,
            MonthlyRequests = 4000000,
            FixedNow = FixedNow,
            Log = _ => { },
        };
        JsonMap doc = new Engine(cfg, opts).Run();
        string json = Output.ResultsText(doc);
        File.WriteAllBytes(Path.Combine(outDir, "results.json"), Py.Utf8NoBom.GetBytes(json));
        File.WriteAllBytes(Path.Combine(outDir, "results.csv"), Py.Utf8NoBom.GetBytes(Output.ResultsCsv(doc)));
        Output.WriteScoreboard(json, Path.Combine(outDir, "scoreboard.html"), new[] { cfg.Root });
        return (outDir, doc, json);
    }

    private static string ReadGolden(string file) => Py.DecodeUtf8(File.ReadAllBytes(Path.Combine(TestPaths.Golden, file)));

    private static void AssertSameText(string expected, string actual)
    {
        if (expected == actual)
        {
            return;
        }
        int i = 0;
        while (i < expected.Length && i < actual.Length && expected[i] == actual[i])
        {
            i++;
        }
        int line = expected.Take(i).Count(c => c == '\n') + 1;
        string Around(string s) => s.Substring(Math.Max(0, i - 200), Math.Min(s.Length, i + 200) - Math.Max(0, i - 200));
        Assert.Fail($"first difference at char {i} (line {line}).\nexpected: …{Around(expected)}…\nactual:   …{Around(actual)}…");
    }

    [Fact]
    public void ResultsJsonMatchesPythonGolden()
    {
        var (_, doc, json) = RunGolden("golden-json");
        JsonMap tool = (JsonMap)doc["tool"]!;
        Assert.Equal("dotnet", tool["language"]);
        Assert.Equal("umbra-evaluator", tool["name"]);
        AssertSameText(NormaliseTool(ReadGolden("results.json")), NormaliseTool(json));
    }

    [Fact]
    public void ResultsCsvMatchesPythonGolden()
    {
        var (dir, _, _) = RunGolden("golden-csv");
        AssertSameText(ReadGolden("results.csv"), Py.DecodeUtf8(File.ReadAllBytes(Path.Combine(dir, "results.csv"))));
    }

    [Fact]
    public void ScoreboardMatchesPythonGolden()
    {
        var (dir, _, _) = RunGolden("golden-html");
        string actual = Py.DecodeUtf8(File.ReadAllBytes(Path.Combine(dir, "scoreboard.html")));
        AssertSameText(NormaliseTool(ReadGolden("scoreboard.html")), NormaliseTool(actual));
    }

    [Fact]
    public void ResultsValidateAgainstSchema()
    {
        var (_, _, json) = RunGolden("golden-schema");
        object? schema = JsonIO.Parse(File.ReadAllText(TestPaths.ResultsSchema));
        Assert.Empty(JsonSchemaLite.Validate(JsonIO.Parse(json), schema));
    }

    [Fact]
    public void ScoreboardCommandReRendersSameBytes()
    {
        var (dir, _, _) = RunGolden("golden-rescoreboard");
        string re = Path.Combine(dir, "re.html");
        var stdout = new StringWriter();
        var stderr = new StringWriter();
        int rc = Umbra.Evaluator.Cli.CliApp.Run(new[] { "scoreboard", "--results", Path.Combine(dir, "results.json"), "--out", re }, stdout, stderr);
        Assert.Equal(0, rc);
        Assert.Equal(File.ReadAllBytes(Path.Combine(dir, "scoreboard.html")), File.ReadAllBytes(re));
    }

    [Fact]
    public void ToolBlockPatternMatchesGolden()
    {
        Assert.Matches(ToolBlock, ReadGolden("results.json"));
        Assert.Matches(ToolBlock, ReadGolden("scoreboard.html"));
    }
}
