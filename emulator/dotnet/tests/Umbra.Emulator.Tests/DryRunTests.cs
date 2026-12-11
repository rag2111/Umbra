using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;
using Xunit;

namespace Umbra.Emulator.Tests;

public class DryRunTests
{
    private static readonly PyDict Cfg = Common.LoadConfig(TestPaths.Config);
    private static readonly List<object?> Cases = Common.LoadDataset(TestPaths.Dataset);
    private static readonly List<SimModel> Models = Common.SimModels(Cfg);

    private static PyDict CaseById(string id) => Cases.Cast<PyDict>().First(c => (string?)c.Get("id") == id);

    private static List<string> Lines(BigInteger seed, long repeat) =>
        DryRun.Simulate(Cfg, Models, Cases, seed, repeat).Select(DryRun.RecordLine).ToList();

    [Fact]
    public void GoldenFileIsByteIdentical()
    {
        byte[] expected = File.ReadAllBytes(TestPaths.Golden);
        string text = string.Concat(Lines(new BigInteger(42), 2).Select(l => l + "\n"));
        byte[] actual = new UTF8Encoding(false).GetBytes(text);

        string[] expectedLines = Encoding.UTF8.GetString(expected).Split('\n');
        string[] actualLines = text.Split('\n');
        Assert.Equal(expectedLines.Length, actualLines.Length);
        for (int i = 0; i < expectedLines.Length; i++)
        {
            Assert.True(expectedLines[i] == actualLines[i], "line " + (i + 1) + " differs:\nexpected: " + expectedLines[i] + "\nactual:   " + actualLines[i]);
        }
        Assert.Equal(expected, actual);
    }

    [Fact]
    public void ModelsFromConfig()
    {
        Assert.Equal(new[] { "production", "foundry-mini", "fw-llama", "bt-qwen", "vllm-onprem" }, Models.Select(m => m.ModelId).ToArray());
        Assert.Equal(0.93, Models[0].Profile.Quality);
        Assert.Equal(0.01, Models[Models.Count - 1].Profile.ErrorRate);
        Assert.Equal("gpt-4o", Models[0].Model);
        Assert.Equal("accounts/fireworks/models/llama-v3p3-70b-instruct", Models[2].Model);
        Assert.Equal("selfhosted", Models[4].ProviderType);
    }

    [Fact]
    public void DeterministicAndComplete()
    {
        List<string> a = Lines(new BigInteger(42), 2);
        List<string> b = Lines(new BigInteger(42), 2);
        List<string> c = Lines(new BigInteger(43), 2);
        Assert.Equal(a, b);
        Assert.NotEqual(a, c);
        Assert.Equal(Cases.Count * 2 * 5, a.Count);

        List<PyDict> recs = DryRun.Simulate(Cfg, Models, Cases, new BigInteger(42), 2);
        List<string> ts = recs.Select(r => (string)r["timestamp"]!).OrderBy(t => t, System.StringComparer.Ordinal).ToList();
        Assert.StartsWith("2026-12-01T00:", ts[0]);
        Assert.True(string.CompareOrdinal(ts[ts.Count - 1], "2026-12-02T00:00:00.000Z") < 0);
        List<PyDict> prod = recs.Where(r => (string?)r["role"] == "production").ToList();
        Assert.All(prod, r => Assert.True(r.ContainsKey("request")));
        Assert.All(recs.Where(r => (string?)r["role"] == "candidate"), r => Assert.False(r.ContainsKey("request")));
        Assert.Equal(Cases.Count * 2, prod.Select(r => (string)r["correlation_id"]!).Distinct().Count());
    }

    [Fact]
    public void LimitAndRepeatThroughSlicing()
    {
        List<object?> first10 = Py.SliceHead(Cases, new BigInteger(10));
        Assert.Equal(10, first10.Count);
        Assert.Equal(Cases.Count - 3, Py.SliceHead(Cases, new BigInteger(-3)).Count);
        Assert.Empty(DryRun.Simulate(Cfg, Models, first10, new BigInteger(7), -1));
    }

    [Fact]
    public void UnitAndUuidMatchPython()
    {
        foreach (var u in PythonSamples.Units)
        {
            double v = DryRun.Unit(new BigInteger(u.Seed), u.Model, u.Key, u.Rep, u.Purpose);
            Assert.Equal(u.Value, PyFloat.Repr(v));
        }
        foreach (var u in PythonSamples.Uuids)
        {
            Assert.Equal(u.Uuid, DryRun.UuidFrom(u.Text));
        }
        Assert.Matches(new Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"), DryRun.UuidFrom("x"));
        Assert.Equal("2026-12-01T00:00:00.025Z", DryRun.IsoMs(DryRun.Start.AddMilliseconds(25)));
    }

    [Fact]
    public void UInt64ToDoubleIsCorrectlyRounded()
    {
        ulong[] samples = { 0UL, 1UL, (1UL << 53) + 1, ulong.MaxValue, 0x8000000000000401UL, 0x8000000000000C00UL, 0x8000000000000400UL, 12345678901234567890UL };
        foreach (ulong s in samples)
        {
            double expected = double.Parse(s.ToString(CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture);
            Assert.Equal(expected, DryRun.UInt64ToDouble(s));
        }
    }

    [Fact]
    public void SentencesMatchPython()
    {
        foreach (var s in PythonSamples.Sentences)
        {
            List<object?> parts = DryRun.Sentences(s.Text).Select(x => (object?)x).ToList();
            Assert.Equal(s.Json, PyJson.Dumps(parts, ensureAscii: false));
        }
    }

    [Fact]
    public void VariantsDegrade()
    {
        Assert.DoesNotContain("\"urgency\"", (string)DryRun.DegradedAnswer(CaseById("ext-001"), "drop_field").Content!);
        Assert.Contains("```json", (string)DryRun.DegradedAnswer(CaseById("ext-001"), "prose_wrap").Content!);
        string altered = (string)DryRun.DegradedAnswer(CaseById("calc-003"), "alter_number").Content!;
        Assert.Single(Regex.Matches(altered, Regex.Escape("810.10")));
        Assert.Equal("technical_support", DryRun.DegradedAnswer(CaseById("cls-001"), "wrong_label").Content);
        var args = (PyDict)DryRun.DegradedAnswer(CaseById("tool-002"), "wrong_argument").ToolCalls[0].Args!;
        Assert.Equal("080190", args["postcode"]);
        Assert.Equal("length", DryRun.DegradedAnswer(CaseById("rag-001"), "truncate").FinishReason);
        Assert.Contains("wrong_language", DryRun.Variants(CaseById("ml-001")));
    }

    [Fact]
    public void TruncateCountsCodePoints()
    {
        var c = new PyDict
        {
            { "id", "x" },
            { "expected", new PyDict { { "type", "text" }, { "answer", "😀😀😀😀ab" } } },
        };
        Assert.Equal("😀😀😀", DryRun.DegradedAnswer(c, "truncate").Content);
        Assert.Equal(2L, DryRun.CompletionTokens(DryRun.GoodAnswer(c)));
    }
}
