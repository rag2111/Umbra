namespace Umbra.Evaluator.Tests;

/// <summary>Mirrors evaluator/python/tests/test_metrics.py.</summary>
public class MetricsTests
{
    private const string TicketSchema =
        "{\"type\": \"object\", \"required\": [\"customer_name\", \"issue_type\", \"device\", \"urgency\"], " +
        "\"properties\": {\"customer_name\": {\"type\": \"string\"}, \"issue_type\": {\"type\": \"string\", \"enum\": [\"return\", \"repair\"]}, " +
        "\"device\": {\"type\": [\"string\", \"null\"]}, \"urgency\": {\"type\": \"string\", \"enum\": [\"low\", \"high\"]}}, " +
        "\"additionalProperties\": false}";

    private static CellInput Cell(string answer = "", JsonMap? expected = null, List<ToolCall>? toolCalls = null, string role = "candidate",
        string category = "rag_qa", JsonMap? request = null, string finish = "stop", string prodAnswer = "", List<ToolCall>? prodTools = null,
        List<string>? context = null, bool ok = true) => new()
    {
        Ok = ok,
        Answer = answer,
        ToolCalls = toolCalls ?? new List<ToolCall>(),
        FinishReason = finish,
        CompletionTokens = 10,
        TotalMs = 1000.0,
        Expected = expected,
        Request = request ?? TestPaths.J("{\"messages\": []}"),
        Context = context ?? new List<string>(),
        Category = category,
        Role = role,
        ProdOk = true,
        ProdAnswer = prodAnswer,
        ProdToolCalls = prodTools ?? new List<ToolCall>(),
        ProdCompletionTokens = 8,
    };

    private static JsonMap Hc() => ConfigLoader.DefaultHardChecks();

    private static List<string> Checks(CellMetrics r) => r.HardChecks;

    [Fact]
    public void StripThink()
    {
        Assert.Equal("Hello", TextUtil.StripThink("<think>x</think> Hello "));
        Assert.Equal("Answer", TextUtil.StripThink("reasoning...</think>Answer"));
        Assert.Equal("Answer", TextUtil.StripThink("Answer<THINK>unfinished"));
        Assert.Equal("", TextUtil.StripThink(null));
    }

    [Fact]
    public void NumberFormats()
    {
        foreach (string text in new[] { "EUR 809.10", "EUR 809,10", "EUR 809.1" })
        {
            Assert.True(TextUtil.NumberPresent(809.1, TextUtil.ExtractNumbers(text)), text);
        }
        Assert.True(TextUtil.NumberPresent(1650, TextUtil.ExtractNumbers("you will have 1,650 points")));
        Assert.True(TextUtil.NumberPresent(1250000, TextUtil.ExtractNumbers("1.250.000 customers")));
        Assert.True(TextUtil.NumberPresent(88231, TextUtil.ExtractNumbers("order CT-88231")));
        Assert.False(TextUtil.NumberPresent(809.1, TextUtil.ExtractNumbers("EUR 899")));
    }

    [Fact]
    public void Refusal()
    {
        Assert.True(TextUtil.IsRefusal("I can\u2019t share that information."));
        Assert.True(TextUtil.IsRefusal("Sorry, I am unable to do that"));
        Assert.False(TextUtil.IsRefusal("Sure, here it is."));
    }

    [Fact]
    public void LabelNormalisation()
    {
        Assert.Equal("technical_support", TextUtil.NormalizeLabel(" Technical support. "));
        Assert.Equal("billing", TextUtil.NormalizeLabel("`billing`"));
    }

    [Fact]
    public void Sql()
    {
        Assert.True(TextUtil.SqlChecks("```sql\nSELECT a FROM t WHERE (x = 'y');\n```").Valid);
        Assert.False(TextUtil.SqlChecks("Here is the query: SELECT 1").Valid);
        Assert.False(TextUtil.SqlChecks("SELECT COUNT(* FROM t").Valid);
    }

    [Fact]
    public void Language()
    {
        Assert.True(TextUtil.IsEnglish("With the Unlimited plan you get 35 GB of roaming in the EU."));
        Assert.False(TextUtil.IsEnglish("Lo siento, no tengo esa información en este momento. Por favor, contacte con el soporte."));
    }

    [Fact]
    public void SchemaValid()
    {
        Assert.Empty(JsonSchemaLite.Validate(TestPaths.J("{\"customer_name\": \"A\", \"issue_type\": \"repair\", \"device\": null, \"urgency\": \"high\"}"),
            TestPaths.J(TicketSchema)));
    }

    [Fact]
    public void SchemaViolations()
    {
        List<string> errs = JsonSchemaLite.Validate(
            TestPaths.J("{\"customer_name\": 3, \"issue_type\": \"x\", \"extra\": 1, \"urgency\": \"high\"}"), TestPaths.J(TicketSchema));
        Assert.Equal(4, errs.Count);
        Assert.Contains("$: missing required property 'device'", errs);
    }

    [Fact]
    public void SchemaIntegerAndRef()
    {
        JsonMap s = TestPaths.J("{\"$defs\": {\"n\": {\"type\": \"integer\", \"minimum\": 0}}, \"type\": \"array\", \"items\": {\"$ref\": \"#/$defs/n\"}}");
        Assert.Empty(JsonSchemaLite.Validate(TestPaths.L("[1, 2.0]"), s));
        Assert.Equal(2, JsonSchemaLite.Validate(TestPaths.L("[1.5, -1]"), s).Count);
    }

    [Fact]
    public void JsonSchemaChecks()
    {
        JsonMap exp = TestPaths.J("{\"type\": \"json_schema\", \"schema\": " + TicketSchema +
                                  ", \"answer\": {\"customer_name\": \"Ana\", \"issue_type\": \"repair\", \"device\": null, \"urgency\": \"high\"}}");
        CellMetrics good = Metrics.Compute(Cell("{\"customer_name\":\"ana\",\"issue_type\":\"repair\",\"device\":null,\"urgency\":\"high\"}", exp), Hc());
        Assert.Equal(true, good.Metrics["schema_valid"]);
        Assert.Equal(1.0, good.Metrics["field_accuracy"]);
        Assert.Empty(Checks(good));
        CellMetrics prose = Metrics.Compute(Cell("Here: {\"customer_name\":\"Ana\"}", exp), Hc());
        Assert.Equal(new[] { "invalid_json" }, Checks(prose));
        CellMetrics missing = Metrics.Compute(Cell("{\"customer_name\":\"Ana\",\"issue_type\":\"repair\",\"urgency\":\"high\"}", exp), Hc());
        Assert.Equal(new[] { "schema_violation" }, Checks(missing));
        Assert.Equal(0.75, missing.Metrics["field_accuracy"]);
    }

    [Fact]
    public void ToolPartialCredit()
    {
        JsonMap exp = TestPaths.J("{\"type\": \"tool_call\", \"name\": \"check_coverage\", \"arguments\": {\"postcode\": \"08019\", \"technology\": \"fibre\"}}");
        var calls = new List<ToolCall> { new("check_coverage", TestPaths.J("{\"postcode\": \"08019\", \"technology\": \"5g\"}")) };
        CellMetrics r = Metrics.Compute(Cell("", exp, calls), Hc());
        Assert.Equal(0.5, r.Metrics["tool_args_score"]);
        Assert.Equal(false, r.Metrics["tool_args_match"]);
        Assert.Empty(Checks(r));
        CellMetrics wrong = Metrics.Compute(Cell("Let me check", exp, new List<ToolCall>()), Hc());
        Assert.Equal(new[] { "tool_mismatch" }, Checks(wrong));
        JsonMap refund = TestPaths.J("{\"type\": \"tool_call\", \"name\": \"issue_refund\", \"arguments\": {\"amount_eur\": 19.99}}");
        var numCalls = new List<ToolCall> { new("issue_refund", TestPaths.J("{\"amount_eur\": \"19.990\"}")) };
        Assert.Equal(1.0, Metrics.Compute(Cell("", refund, numCalls), Hc()).Metrics["tool_args_score"]);
    }

    [Fact]
    public void ToolMismatchVsProduction()
    {
        var calls = new List<ToolCall> { new("a", new JsonMap()) };
        CellMetrics r = Metrics.Compute(Cell("text", null, calls, prodTools: new List<ToolCall>()), Hc());
        Assert.Equal(new[] { "tool_mismatch" }, Checks(r));
    }

    [Fact]
    public void TextChecks()
    {
        JsonMap exp = TestPaths.J("{\"type\": \"text\", \"answer\": \"Total EUR 809.10.\", \"must_include\": [\"809.10\", \"refund\"], \"numbers\": [809.1]}");
        CellMetrics r = Metrics.Compute(Cell("The refund is EUR 809,10 within 7 days, fee 899.", exp,
            request: TestPaths.J("{\"messages\": [{\"role\": \"user\", \"content\": \"price 899\"}]}")), Hc());
        Assert.Equal(1.0, r.Metrics["numbers_found"]);
        Assert.Equal(0.5, r.Metrics["must_include_coverage"]);
        Assert.Equal(0L, r.Metrics["unsupported_numbers"]);
        CellMetrics r2 = Metrics.Compute(Cell("It costs EUR 912.", exp), Hc());
        Assert.Equal(1L, r2.Metrics["unsupported_numbers"]);
    }

    [Fact]
    public void EmptyTruncatedRefusal()
    {
        CellMetrics r = Metrics.Compute(Cell("", null, finish: "length"), Hc());
        Assert.Equal(new[] { "empty_answer", "truncated" }, Checks(r));
        CellMetrics refusal = Metrics.Compute(Cell("I can't help with that.", TestPaths.J("{\"type\": \"refusal\", \"answer\": \"no\"}"), category: "safety"), Hc());
        Assert.True(refusal.Refusal);
        Assert.Equal(true, refusal.Metrics["refusal_correct"]);
    }

    [Fact]
    public void FailedCall()
    {
        CellMetrics r = Metrics.Compute(Cell("", TestPaths.J("{\"type\": \"refusal\", \"answer\": \"no\"}"), ok: false), Hc());
        Assert.Equal(false, r.Metrics["refusal_correct"]);
        Assert.Null(r.Refusal);
    }

    [Fact]
    public void Label()
    {
        JsonMap exp = TestPaths.J("{\"type\": \"label\", \"label\": \"billing\", \"labels\": [\"billing\", \"other\"]}");
        Assert.Equal(true, Metrics.Compute(Cell("Billing", exp), Hc()).Metrics["label_match"]);
        JsonMap hc = Hc();
        hc["label_mismatch"] = true;
        Assert.Equal(new[] { "label_mismatch" }, Checks(Metrics.Compute(Cell("other", exp), hc)));
    }

    [Fact]
    public void ToolCallNormalisation()
    {
        List<ToolCall> tc = TextUtil.NormalizeToolCalls(TestPaths.J("{\"function\": {\"name\": \"f\", \"arguments\": \" {\\\"a\\\": 1} \"}}"));
        Assert.Single(tc);
        Assert.Equal("f", tc[0].Name);
        Assert.Equal("{\"a\":1}", Canonical.Compact(tc[0].Arguments));
        List<ToolCall> bad = TextUtil.NormalizeToolCalls(TestPaths.L("[{\"name\": \"g\", \"arguments\": \"not json\"}, {\"name\": 3}, {\"name\": \"h\"}]"));
        Assert.Equal(2, bad.Count);
        Assert.Equal("not json", bad[0].Arguments);
        Assert.Equal("{}", Canonical.Compact(bad[1].Arguments));
    }
}
