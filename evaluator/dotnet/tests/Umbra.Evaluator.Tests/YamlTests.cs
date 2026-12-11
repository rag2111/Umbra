namespace Umbra.Evaluator.Tests;

/// <summary>MiniYaml must produce exactly what PyYAML safe_load produces (golden/yaml/*.json were written by Python).</summary>
public class YamlTests
{
    [Theory]
    [InlineData("config/rubrics/default.yaml", "default.yaml.json")]
    [InlineData("config/rubrics/strict-json.yaml", "strict-json.yaml.json")]
    [InlineData("config/umbra.config.yaml", "umbra.config.yaml.json")]
    [InlineData("config/umbra.config.example.yaml", "umbra.config.example.yaml.json")]
    public void MatchesPyYaml(string relPath, string golden)
    {
        object? parsed = MiniYaml.Load(Path.Combine(TestPaths.Root, relPath));
        string expected = File.ReadAllText(Path.Combine(TestPaths.Golden, "yaml", golden)).TrimEnd('\n');
        Assert.Equal(expected, Canonical.Compact(parsed));
    }

    [Fact]
    public void BlockScalarsAndChomping()
    {
        const string text = "a: |\n  line 1\n\n    indented\n  line 3\n\n\nb: |-\n  x\n  y\nc: |+\n  k\n\nd: >\n  one\n  two\n\n  three\ne: end\n";
        JsonMap m = (JsonMap)MiniYaml.Parse(text)!;
        Assert.Equal("line 1\n\n  indented\nline 3\n", m["a"]);
        Assert.Equal("x\ny", m["b"]);
        Assert.Equal("k\n\n", m["c"]);
        Assert.Equal("one two\nthree\n", m["d"]);
        Assert.Equal("end", m["e"]);
    }

    [Fact]
    public void ScalarsFlowAndSequences()
    {
        const string text =
            "# comment\n" +
            "n: ~\nt: yes\nf: Off\ni: 42\nneg: -7\nhex: 0x1F\noct: 010\nfl: 0.30\nexp: 1.5e+3\nnoexp: 1e5\ninf: .inf\n" +
            "date: 2024-10-21\nurl: https://x.example.com/v1 # trailing\nhash: C#sharp\n" +
            "q1: 'it''s'\nq2: \"tab\\tq\\\"\\u00e9\"\n" +
            "flow: { a: 1, b: [x, \"y, z\"], c: { d: null } }\n" +
            "list:\n  - one\n  - k: v\n    k2: [1, 2]\n  -\n    nested: true\n  - - deep\nsame:\n- a\n- b\nempty:\nlast: \"Bearer \"\n";
        JsonMap m = (JsonMap)MiniYaml.Parse(text)!;
        Assert.Null(m["n"]);
        Assert.Equal(true, m["t"]);
        Assert.Equal(false, m["f"]);
        Assert.Equal(42L, m["i"]);
        Assert.Equal(-7L, m["neg"]);
        Assert.Equal(31L, m["hex"]);
        Assert.Equal(8L, m["oct"]);
        Assert.Equal(0.3, m["fl"]);
        Assert.Equal(1500.0, m["exp"]);
        Assert.Equal("1e5", m["noexp"]);
        Assert.Equal(double.PositiveInfinity, m["inf"]);
        Assert.Equal("2024-10-21", m["date"]);
        Assert.Equal("https://x.example.com/v1", m["url"]);
        Assert.Equal("C#sharp", m["hash"]);
        Assert.Equal("it's", m["q1"]);
        Assert.Equal("tab\tq\"é", m["q2"]);
        Assert.Equal("{\"a\":1,\"b\":[\"x\",\"y, z\"],\"c\":{\"d\":null}}", Canonical.Compact(m["flow"]));
        Assert.Equal("[\"one\",{\"k\":\"v\",\"k2\":[1,2]},{\"nested\":true},[\"deep\"]]", Canonical.Compact(m["list"]));
        Assert.Equal("[\"a\",\"b\"]", Canonical.Compact(m["same"]));
        Assert.Null(m["empty"]);
        Assert.Equal("Bearer ", m["last"]);
    }

    [Fact]
    public void EmptyDocument()
    {
        Assert.Null(MiniYaml.Parse("# nothing\n\n"));
    }
}
