using System;
using System.Collections.Generic;
using System.Linq;
using System.Numerics;
using Xunit;

namespace Umbra.Emulator.Tests;

/// <summary>Number / JSON / YAML / CSV / PRNG formatting against values generated with the Python reference.</summary>
public class FormatTests
{
    [Fact]
    public void FloatFormattingMatchesPython()
    {
        Assert.True(PythonSamples.Floats.Length > 100);
        foreach (var s in PythonSamples.Floats)
        {
            double x = BitConverter.Int64BitsToDouble(s.Bits);
            Assert.Equal(s.Repr, PyFloat.Repr(x));
            Assert.Equal(s.Repr, Py.Str(x));
            Assert.Equal(s.Compact, PyFloat.Plain(x));
            Assert.Equal(s.Compact, PyJson.Compact(x));
            Assert.Equal(s.Repr, PyJson.Dumps(x));
            if (s.Round1 == "InvalidOperation")
            {
                Assert.Throws<InvalidOperationException>(() => PyFloat.RoundHalfUp(x, 1));
            }
            else
            {
                Assert.Equal(s.Round1, PyFloat.Repr(PyFloat.RoundHalfUp(x, 1)));
            }
            Assert.Equal(s.Fixed1, PyFloat.FormatFixed(x, 1));
            Assert.Equal(s.Fixed2, PyFloat.FormatFixed(x, 2));
            Assert.Equal(s.Fixed0, PyFloat.FormatFixed(x, 0));
            Assert.Equal(s.PyRound1, PyFloat.Repr(PyFloat.PyRound(x, 1)));
        }
    }

    [Fact]
    public void SpecExamples()
    {
        Assert.Equal("7", PyFloat.Plain(7.0));
        Assert.Equal("0.00006711", PyFloat.Plain(6.711e-05));
        Assert.Equal("10000000000000000", PyFloat.Plain(1e16));
        Assert.Equal("0", PyFloat.Plain(-0.0));
        Assert.Equal(1.01, PyFloat.RoundHalfUp(1.005, 2));
        Assert.Equal("NaN", PyFloat.JsonRepr(double.NaN));
        Assert.Equal("-Infinity", PyFloat.Plain(double.NegativeInfinity));
    }

    [Fact]
    public void JsonWritersMatchPython()
    {
        foreach (var s in PythonSamples.Json)
        {
            object? value = PyJson.Loads(s.Json);
            Assert.Equal(s.Compact, PyJson.Compact(value));
            Assert.Equal(s.DumpsAscii, PyJson.Dumps(value, ensureAscii: true));
            Assert.Equal(s.DumpsUnicode, PyJson.Dumps(value, ensureAscii: false));
        }
    }

    [Fact]
    public void JsonKeepsKeyOrderAndPythonNumberTypes()
    {
        var d = (PyDict)PyJson.Loads("{\"z\": 1, \"a\": 2.0, \"m\": 1e2, \"z\": 3, \"big\": 123456789012345678901234567890}")!;
        Assert.Equal(new[] { "z", "a", "m", "big" }, d.Keys.ToArray());
        Assert.Equal(3L, d["z"]);
        Assert.IsType<double>(d["a"]);
        Assert.IsType<double>(d["m"]);
        Assert.IsType<BigInteger>(d["big"]);
        Assert.Equal("{\"z\": 3, \"a\": 2.0, \"m\": 100.0, \"big\": 123456789012345678901234567890}", PyJson.Dumps(d));
        Assert.Equal("{\"a\":2,\"big\":123456789012345678901234567890,\"m\":100,\"z\":3}", PyJson.Compact(d));
        Assert.Throws<EmulatorError>(() => PyJson.Loads("{\"a\": 1,}"));
    }

    [Fact]
    public void CodePointKeyOrder()
    {
        var d = new PyDict { { "\uE000", 1L }, { "😀", 2L }, { "a", 3L } };
        Assert.Equal("{\"a\":3,\"\uE000\":1,\"😀\":2}", PyJson.Compact(d));
    }

    [Fact]
    public void YamlMiniMatchesPython()
    {
        Assert.Equal(PythonSamples.YamlCompact, PyJson.Compact(YamlMini.Loads(PythonSamples.YamlInput)));
    }

    [Fact]
    public void YamlConfig()
    {
        var cfg = (PyDict)YamlMini.Loads(Py.ReadText(TestPaths.Config))!;
        var candidates = (List<object?>)cfg["candidates"]!;
        var auth = (PyDict)((PyDict)candidates[3]!)["auth"]!;
        Assert.Equal("Bearer ", auth["prefix"]);
        var prod = (PyDict)cfg["production"]!;
        Assert.Equal(2.5, ((PyDict)prod["pricing"]!)["input_per_1m"]);
        Assert.Equal("2024-10-21", prod["api_version"]);
        var shadow = (PyDict)((PyDict)cfg["apim"]!)["shadow"]!;
        Assert.Equal("[\"chat/completions\"]", PyJson.Compact(shadow["include_operations"]));

        var example = (PyDict)YamlMini.Loads(Py.ReadText(System.IO.Path.Combine(TestPaths.Root, "config", "umbra.config.example.yaml")))!;
        Assert.Equal(4, ((List<object?>)example["candidates"]!).Count);
        Assert.Equal("auto", ((PyDict)example["evaluation"]!)["monthly_requests"]);
    }

    [Fact]
    public void CsvReaderMatchesPython()
    {
        foreach (var s in PythonSamples.Csv)
        {
            List<object?> rows = PyCsv.Read(s.Input.TrimStart('\uFEFF'))
                .Select(r => (object?)r.Select(f => (object?)f).ToList())
                .ToList();
            Assert.Equal(s.Rows, PyJson.Dumps(rows, ensureAscii: false));
        }
    }

    [Fact]
    public void MersenneTwisterMatchesPython()
    {
        var r = new PyRandom(new BigInteger(42));
        Assert.Equal(PythonSamples.Random42, Enumerable.Range(0, PythonSamples.Random42.Length).Select(_ => PyFloat.Repr(r.Random())).ToArray());
        var u = new PyRandom(new BigInteger(42));
        Assert.Equal(PythonSamples.Uniform42_0_800, Enumerable.Range(0, PythonSamples.Uniform42_0_800.Length).Select(_ => PyFloat.Repr(u.Uniform(0, 800))).ToArray());
    }

    [Fact]
    public void PythonTextPrimitives()
    {
        Assert.Equal(new[] { "a", "b", "", "c" }, Py.SplitLines("a\r\nb\u2028\nc").ToArray());
        Assert.Equal("x", Py.Strip("\u00a0\u3000 x\u001c\n"));
        Assert.Equal(3, Py.CpLen("a😀b"));
        Assert.Equal("a😀", Py.HeadCp("a😀b", 2));
        Assert.Equal("istanbul", Py.AsciiLower("ISTANBUL"));
        Assert.Equal("\u0130", Py.AsciiLower("\u0130"));
        Assert.True(Py.TryParseInt(" 4_2 ", out BigInteger v) && v == 42);
        Assert.False(Py.TryParseInt("4__2", out _));
        Assert.True(Py.TryParseFloat("1.", out double f) && f == 1.0);
        Assert.True(Py.TryParseFloat("-inf", out double ninf) && double.IsNegativeInfinity(ninf));
        Assert.Equal("None", Py.Str(null));
        Assert.Equal("['a', \"b'c\", 1.5, None, True]", Py.Str(new List<object?> { "a", "b'c", 1.5, null, true }));
        Assert.True(Py.Equal(1L, 1.0));
        Assert.True(Py.Equal(true, 1L));
        Assert.False(Py.Equal("1", 1L));
        Assert.Equal(OperatingSystem.IsWindows() ? "a\\b" : "a/b", Py.PathStr("./a//./b/"));
        Assert.Equal(".csv", DatasetConverter.Suffix("dir/My.File.csv"));
        Assert.Equal(string.Empty, DatasetConverter.Suffix("dir/.csv"));
    }

    [Fact]
    public void StatusPercentiles()
    {
        var s = new EmulatorStatus();
        s.Start("x", 2, new[] { "production" });
        s.Record("production", true, 100.0);
        s.Record("production", false, 300.0);
        PyDict snap = s.Snapshot();
        var m = (PyDict)((PyDict)snap["models"]!)["production"]!;
        Assert.Equal(1L, m["errors"]);
        Assert.Equal(200.0, m["p50"]);
        Assert.Equal(290.0, m["p95"]);
        Assert.Equal("x", snap["mode"]);
        Assert.Equal("{\"mode\": \"x\", \"total\": 2, \"done\": 2", PyJson.Dumps(snap).Substring(0, 35));
    }
}
