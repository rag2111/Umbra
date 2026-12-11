namespace Umbra.Evaluator.Tests;

/// <summary>Mirrors evaluator/python/tests/test_canonical.py; expected values generated with the Python reference.</summary>
public class CanonicalTests
{
    [Fact]
    public void RoundHalfAwayFromZero()
    {
        Assert.Equal(3.0, Canonical.Rnd(2.5, 0));
        Assert.Equal(-3.0, Canonical.Rnd(-2.5, 0));
        Assert.Equal(0.13, Canonical.Rnd(0.125, 2));
        Assert.Equal(1.01, Canonical.Rnd(1.005, 2));
        Assert.Equal(0.1235, Canonical.Rnd(0.12345, 4));
        Assert.Equal(0.0, Canonical.Rnd(-0.00001, 4));
        Assert.False(double.IsNegative(Canonical.Rnd(-0.00001, 4)!.Value));
        Assert.Null(Canonical.Rnd(null, 4));
        Assert.Null(Canonical.Rnd(double.NaN, 4));
        Assert.Null(Canonical.Rnd(double.PositiveInfinity, 4));
        Assert.Equal(2.68, Canonical.Rnd(2.675, 2));
        Assert.Equal(0.29, Canonical.Rnd(0.285, 2));
        Assert.Equal(1.005, Canonical.Rnd(1.0049999999999999, 3));
        Assert.Equal(0.0001, Canonical.Rnd(0.00005, 4));
        Assert.Equal(0.0002, Canonical.Rnd(0.00015, 4));
    }

    // value, fmt_num(value), [rnd(value, p) for p in (0, 1, 2, 4, 6, 8)] — from Python
    public static IEnumerable<object[]> RoundSamples() => new[]
    {
        new object[] { 0.1 + 0.2, "0.30000000000000004", new[] { 0.0, 0.3, 0.3, 0.3, 0.3, 0.3 } },
        new object[] { 1.0 / 3.0, "0.3333333333333333", new[] { 0.0, 0.3, 0.33, 0.3333, 0.333333, 0.33333333 } },
        new object[] { 2.0 / 3.0, "0.6666666666666666", new[] { 1.0, 0.7, 0.67, 0.6667, 0.666667, 0.66666667 } },
        new object[] { 1e-07, "0.0000001", new[] { 0.0, 0.0, 0.0, 0.0, 0.0, 1e-07 } },
        new object[] { 123456789.125, "123456789.125", new[] { 123456789.0, 123456789.1, 123456789.13, 123456789.125, 123456789.125, 123456789.125 } },
        new object[] { 0.5, "0.5", new[] { 1.0, 0.5, 0.5, 0.5, 0.5, 0.5 } },
        new object[] { 2.675, "2.675", new[] { 3.0, 2.7, 2.68, 2.675, 2.675, 2.675 } },
        new object[] { 1.0000000000000002, "1.0000000000000002", new[] { 1.0, 1.0, 1.0, 1.0, 1.0, 1.0 } },
        new object[] { 0.000123456, "0.000123456", new[] { 0.0, 0.0, 0.0, 0.0001, 0.000123, 0.00012346 } },
        new object[] { 1e15, "1000000000000000", new[] { 1e15, 1e15, 1e15, 1e15, 1e15, 1e15 } },
        new object[] { 123456789012.5, "123456789012.5", new[] { 123456789013.0, 123456789012.5, 123456789012.5, 123456789012.5, 123456789012.5, 123456789012.5 } },
        new object[] { -1.5e-10, "-0.00000000015", new[] { 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 } },
        new object[] { 3.14159, "3.14159", new[] { 3.0, 3.1, 3.14, 3.1416, 3.14159, 3.14159 } },
    };

    [Theory]
    [MemberData(nameof(RoundSamples))]
    public void RoundingAndFormattingMatchPython(double value, string fmt, double[] rounded)
    {
        Assert.Equal(fmt, Canonical.FmtDouble(value));
        int[] places = { 0, 1, 2, 4, 6, 8 };
        for (int i = 0; i < places.Length; i++)
        {
            Assert.Equal(rounded[i], Canonical.Rnd(value, places[i]));
        }
    }

    [Fact]
    public void FmtNum()
    {
        Assert.Equal("7", Canonical.FmtNum(7.0));
        Assert.Equal("0.1", Canonical.FmtNum(0.1));
        Assert.Equal("0.00006711", Canonical.FmtNum(6.711e-05));
        Assert.Equal("10000000000000000", Canonical.FmtNum(1e16));
        Assert.Equal("0", Canonical.FmtNum(-0.0));
        Assert.Equal("12", Canonical.FmtNum(12L));
        Assert.Equal("12", Canonical.FmtNum(12));
        Assert.Equal("1234.5", Canonical.FmtNum(1234.5));
        Assert.Equal("true", Canonical.FmtNum(true));
        Assert.Equal("0." + new string('0', 323) + "5", Canonical.FmtDouble(5e-324));
    }

    [Theory]
    [InlineData(1e16, "1e+16")]
    [InlineData(1.5e-05, "1.5e-05")]
    [InlineData(0.0001, "0.0001")]
    [InlineData(123.0, "123.0")]
    [InlineData(1e22, "1e+22")]
    [InlineData(-2.5, "-2.5")]
    [InlineData(1234567890123456.0, "1234567890123456.0")]
    [InlineData(12345678901234567.0, "1.2345678901234568e+16")]
    [InlineData(0.1, "0.1")]
    [InlineData(5e-324, "5e-324")]
    public void FloatReprMatchesPython(double value, string repr)
    {
        Assert.Equal(repr, Py.FloatRepr(value));
    }

    [Fact]
    public void SortedIndented()
    {
        var obj = new JsonMap
        {
            ["b"] = 1L,
            ["a"] = new List<object?> { 1L, 2.5, null, true },
            ["c"] = new JsonMap(),
        };
        Assert.Equal("{\n  \"a\": [\n    1,\n    2.5,\n    null,\n    true\n  ],\n  \"b\": 1,\n  \"c\": {}\n}", Canonical.Dumps(obj));
    }

    [Fact]
    public void CompactAndCodePointOrder()
    {
        Assert.Equal("{\"a\":[],\"z\":\"é\"}", Canonical.Compact(new JsonMap { ["z"] = "é", ["a"] = new List<object?>() }));
        var obj = new JsonMap
        {
            ["z"] = 1L,
            ["A"] = new List<object?> { 1.0, 2.5, null, true, false, "x\u2028y</" },
            ["\ue000"] = new JsonMap(),
            ["😀"] = new List<object?>(),
            ["é"] = new JsonMap { ["b"] = -0.0, ["a"] = 6.711e-05 },
            ["n"] = 1000000000000000L,
            ["f"] = 1e16,
        };
        Assert.Equal(
            "{\n  \"A\": [\n    1,\n    2.5,\n    null,\n    true,\n    false,\n    \"x\u2028y</\"\n  ],\n  \"f\": 10000000000000000,\n" +
            "  \"n\": 1000000000000000,\n  \"z\": 1,\n  \"é\": {\n    \"a\": 0.00006711,\n    \"b\": 0\n  },\n  \"\ue000\": {},\n  \"😀\": []\n}",
            Canonical.Dumps(obj));
        Assert.Equal(
            "{\"A\":[1,2.5,null,true,false,\"x\u2028y</\"],\"f\":10000000000000000,\"n\":1000000000000000,\"z\":1," +
            "\"é\":{\"a\":0.00006711,\"b\":0},\"\ue000\":{},\"😀\":[]}",
            Canonical.Compact(obj));
    }

    [Fact]
    public void Escaping()
    {
        Assert.Equal("\"a\\\"b\\\\c\\n\\t\\u0001</\"", Canonical.JsonStr("a\"b\\c\n\t\u0001</"));
        Assert.Equal("\"\\b\\f\\r\\u001f\"", Canonical.JsonStr("\b\f\r\u001f"));
    }

    [Fact]
    public void TruncateCountsCodePoints()
    {
        Assert.Equal("abc…[truncated]", Canonical.Truncate("abcdef", 3));
        Assert.Equal("abc", Canonical.Truncate("abc", 3));
        Assert.Equal("😀😀", Canonical.Truncate("😀😀", 2));
        Assert.Equal("😀😀…[truncated]", Canonical.Truncate("😀😀😀", 2));
        Assert.Null(Canonical.Truncate(null, 3));
    }

    [Fact]
    public void AsciiLowerOnly()
    {
        Assert.Equal("abc İ \u212a", Canonical.AsciiLower("ABC İ \u212a"));
    }

    [Fact]
    public void Percentiles()
    {
        var v = new List<double> { 10.0, 20.0, 30.0, 40.0 };
        Assert.Equal(25.0, Stats.Percentile(v, 50));
        Assert.Equal(38.5, Stats.Percentile(v, 95));
        Assert.Equal(5.0, Stats.Percentile(new[] { 5.0 }, 99));
        Assert.Null(Stats.Percentile(new List<double>(), 50));
        Assert.Equal(2.0, Stats.Median(new[] { 3.0, 1.0, 2.0 }));
        Assert.Equal(1.5, Stats.Mean(new List<double> { 1.0, 2.0 }));
        Assert.Equal(96.36, Stats.Percentile(new[] { 1.5, 2.25, 9.0, 100.0, 3.0 }, 99));
    }

    [Fact]
    public void JsonParsePreservesOrderAndTypes()
    {
        JsonMap m = TestPaths.J("{\"b\": 1, \"a\": 2.0, \"c\": [true, null, \"x\"], \"b\": 3}");
        Assert.Equal(new[] { "b", "a", "c" }, m.Keys.ToArray());
        Assert.Equal(3L, m["b"]);
        Assert.Equal(2.0, m["a"]);
        Assert.False(JsonIO.TryParse("{\"a\": NaN}", out _));
        Assert.False(JsonIO.TryParse("[1, 2,]", out _));
        Assert.False(JsonIO.TryParse("{\"a\": 1} // c", out _));
    }
}
