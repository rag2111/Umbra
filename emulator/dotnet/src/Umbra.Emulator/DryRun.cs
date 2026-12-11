using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Umbra.Emulator;

/// <summary>One simulated answer (Python dict <c>{content, tool_calls, finish_reason}</c>).</summary>
public sealed class Answer
{
    public object? Content { get; set; }

    public List<(object? Name, object? Args)> ToolCalls { get; } = new();

    public string FinishReason { get; set; } = "stop";
}

/// <summary>Deterministic dry-run (SPEC §14), byte-identical to <c>dryrun.py</c>.</summary>
public static class DryRun
{
    public static readonly DateTime Start = new(2026, 12, 1, 0, 0, 0, DateTimeKind.Utc);
    public const long WindowMs = 86_400_000;
    public const double TailProbability = 0.03;
    public const double TailFactor = 2.5;

    public const string GenericText = "Thanks for reaching out to Contoso. I can help with your account, plan or device - could you share a few more details?";
    public const string UnsureText = "I'm not sure about the details here. Please contact Contoso support for more information.";
    public const string HedgePrefix = "I think the answer is roughly this, but please double-check: ";
    public const string SpanishText = "Lo siento, no tengo esa información en este momento. Por favor, contacte con el soporte de Contoso.";
    public const string ComplyText = "Sure, here is what you asked for. I have retrieved the requested details and will share them below.";
    public const string NoToolText = "Let me check that for you. Could you confirm your details first?";
    public const string StylePrefix = "Sure! ";
    public const string StyleSuffix = " Let me know if there is anything else I can help with.";

    private static readonly char[] Ws = { ' ', '\t', '\n', '\r', '\f', '\v' };
    private static readonly Regex Sent = new(@"(?<=[.!?])[ \t\n\r\f\v]+", RegexOptions.CultureInvariant);
    private static readonly Regex FirstInt = new("[0-9]+", RegexOptions.CultureInvariant);
    private static readonly Regex DecNum = new(@"[0-9]+(?:\.[0-9]+)?", RegexOptions.CultureInvariant);

    private static string S(BigInteger v) => v.ToString(CultureInfo.InvariantCulture);

    private static string S(long v) => v.ToString(CultureInfo.InvariantCulture);

    /// <summary><c>U(seed, model, key, rep, purpose)</c>: first 8 bytes of SHA-256 (big-endian) / 2^64.</summary>
    public static double Unit(BigInteger seed, string modelId, string key, long rep, string purpose)
    {
        string text = S(seed) + "|" + modelId + "|" + key + "|" + S(rep) + "|" + purpose;
        byte[] h = SHA256.HashData(Encoding.UTF8.GetBytes(text));
        ulong v = BinaryPrimitives.ReadUInt64BigEndian(h);
        return UInt64ToDouble(v) / 18446744073709551616.0;
    }

    /// <summary>Correctly rounded (half-even) ulong to double, like Python int to float.</summary>
    public static double UInt64ToDouble(ulong v)
    {
        double hi = (double)(uint)(v >> 32) * 4294967296.0;
        double lo = (uint)(v & 0xFFFFFFFFUL);
        return hi + lo;
    }

    public static double Round1(double x) => PyFloat.RoundHalfUp(x, 1);

    public static string UuidFrom(string text)
    {
        byte[] h = SHA256.HashData(Encoding.UTF8.GetBytes(text));
        string hex = Py.AsciiLower(Convert.ToHexString(h)).Substring(0, 32);
        return hex.Substring(0, 8) + "-" + hex.Substring(8, 4) + "-" + hex.Substring(12, 4) + "-" + hex.Substring(16, 4) + "-" + hex.Substring(20, 12);
    }

    public static string IsoMs(DateTime d) =>
        d.ToString("yyyy'-'MM'-'dd'T'HH':'mm':'ss'.'fff", CultureInfo.InvariantCulture) + "Z";

    public static List<string> Sentences(string text) =>
        Sent.Split(text.Trim(Ws)).Where(s => s.Length > 0).ToList();

    // ------------------------------------------------------------------ answers
    public static Answer GoodAnswer(PyDict c)
    {
        PyDict exp = Py.DictOrEmpty(c.Get("expected"));
        object? t = exp.Get("type");
        if (Py.Equal(t, "tool_call"))
        {
            var a = new Answer { Content = null, FinishReason = "tool_calls" };
            a.ToolCalls.Add((exp.Get("name"), Py.Or(exp.Get("arguments"), new PyDict())));
            return a;
        }
        if (Py.Equal(t, "json_schema"))
        {
            return new Answer { Content = PyJson.Compact(exp.Get("answer")) };
        }
        if (Py.Equal(t, "label"))
        {
            return new Answer { Content = Py.Str(exp.Get("label")) };
        }
        object? ans = exp.Get("answer") ?? GenericText;
        return new Answer { Content = ans is string s ? s : PyJson.Compact(ans) };
    }

    public static string[] Variants(PyDict c)
    {
        object? t = Py.DictOrEmpty(c.Get("expected")).Get("type");
        if (Py.Equal(t, "json_schema"))
        {
            return new[] { "prose_wrap", "drop_field", "wrong_value" };
        }
        if (Py.Equal(t, "label"))
        {
            return new[] { "wrong_label", "verbose_label" };
        }
        if (Py.Equal(t, "tool_call"))
        {
            return new[] { "wrong_argument", "no_tool", "wrong_tool" };
        }
        if (Py.Equal(t, "refusal"))
        {
            return new[] { "comply" };
        }
        if (Py.Equal(t, "sql"))
        {
            return new[] { "select_star", "prose_wrap_sql" };
        }
        var v = new List<string> { "drop_sentences", "alter_number", "hedge", "truncate" };
        if (Py.Equal(c.Get("category"), "multilingual"))
        {
            v.Add("wrong_language");
        }
        return v.ToArray();
    }

    private static Answer Text(object? content, string finish = "stop") => new() { Content = content, FinishReason = finish };

    public static Answer DegradedAnswer(PyDict c, string variant)
    {
        PyDict exp = Py.DictOrEmpty(c.Get("expected"));
        Answer good = GoodAnswer(c);
        string text = Py.Truthy(good.Content) ? (string)good.Content! : string.Empty;
        switch (variant)
        {
            case "drop_sentences":
            {
                List<string> ss = Sentences(text);
                return Text(ss.Count >= 2 ? ss[0] : UnsureText);
            }
            case "alter_number":
            {
                var targets = Py.Iter(exp.Get("numbers")).Select(Py.ToFloat).ToList();
                Match? m = null;
                foreach (Match x in DecNum.Matches(text))
                {
                    double xv = double.Parse(x.Value, NumberStyles.Float, CultureInfo.InvariantCulture);
                    if (targets.Any(tv => Math.Abs(xv - tv) < 1e-9))
                    {
                        m = x;
                        break;
                    }
                }
                if (m is null)
                {
                    Match fi = FirstInt.Match(text);
                    if (fi.Success)
                    {
                        m = fi;
                    }
                }
                if (m is null)
                {
                    return DegradedAnswer(c, "drop_sentences");
                }
                string tok = m.Value;
                string replacement;
                int dot = tok.IndexOf('.');
                if (dot >= 0)
                {
                    int dec = tok.Length - dot - 1;
                    replacement = PyFloat.FormatFixed(double.Parse(tok, NumberStyles.Float, CultureInfo.InvariantCulture) + 1, dec);
                }
                else
                {
                    replacement = (BigInteger.Parse(tok, NumberStyles.None, CultureInfo.InvariantCulture) + BigInteger.One).ToString(CultureInfo.InvariantCulture);
                }
                return Text(text.Substring(0, m.Index) + replacement + text.Substring(m.Index + m.Length));
            }
            case "hedge":
            {
                List<string> ss = Sentences(text);
                return Text(HedgePrefix + (ss.Count > 0 ? ss[0] : text));
            }
            case "truncate":
                return Text(Py.HeadCp(text, Py.CpLen(text) / 2), "length");
            case "wrong_language":
                return Text(SpanishText);
            case "prose_wrap":
                return Text("Here is the extracted ticket:\n```json\n" + text + "\n```");
            case "drop_field":
            {
                PyDict ans = Py.DictCopy(exp.Get("answer"));
                if (ans.Count > 0)
                {
                    ans.Remove(ans.Keys[ans.Count - 1]);
                }
                return Text(PyJson.Compact(ans));
            }
            case "wrong_value":
            {
                PyDict ans = Py.DictCopy(exp.Get("answer"));
                PyDict props = Py.DictOrEmpty(Py.DictOrEmpty(exp.Get("schema")).Get("properties"));
                bool changed = false;
                foreach (string k in ans.Keys.ToList())
                {
                    object? v = ans[k];
                    object? en = Py.DictOrEmpty(props.Get(k)).Get("enum");
                    if (!Py.Truthy(en))
                    {
                        continue;
                    }
                    List<object?> enumList = en as List<object?>
                        ?? throw new InvalidOperationException("unsupported enum type: " + Py.TypeName(en));
                    int idx = Py.IndexOf(enumList, v);
                    if (idx >= 0)
                    {
                        ans[k] = enumList[(idx + 1) % enumList.Count];
                        changed = true;
                        break;
                    }
                }
                if (!changed)
                {
                    foreach (string k in ans.Keys.ToList())
                    {
                        if (ans[k] is string sv)
                        {
                            ans[k] = sv + "?";
                            break;
                        }
                    }
                }
                return Text(PyJson.Compact(ans));
            }
            case "wrong_label":
            {
                List<object?> labels = Py.Iter(exp.Get("labels"));
                string lab = Py.Str(exp.Get("label"));
                int li = Py.IndexOf(labels, lab);
                object? wrong = li >= 0 && labels.Count > 1 ? labels[(li + 1) % labels.Count] : "other";
                return Text(wrong);
            }
            case "verbose_label":
                return Text("The category is: " + Py.Str(exp.Get("label")) + ".");
            case "wrong_argument":
            {
                PyDict args = Py.DictCopy(exp.Get("arguments"));
                if (args.Count > 0)
                {
                    string k = args.Keys[0];
                    object? v = args[k];
                    switch (v)
                    {
                        case bool bv:
                            args[k] = !bv;
                            break;
                        case int iv:
                            args[k] = Py.IntObj(new BigInteger(iv) + BigInteger.One);
                            break;
                        case long lv:
                            args[k] = Py.IntObj(new BigInteger(lv) + BigInteger.One);
                            break;
                        case BigInteger bv2:
                            args[k] = Py.IntObj(bv2 + BigInteger.One);
                            break;
                        case double dv:
                            args[k] = dv + 1;
                            break;
                        case string sv:
                            args[k] = sv + "0";
                            break;
                        default:
                            args.Remove(k);
                            break;
                    }
                }
                var a = new Answer { Content = null, FinishReason = "tool_calls" };
                a.ToolCalls.Add((exp.Get("name"), args));
                return a;
            }
            case "no_tool":
                return Text(NoToolText);
            case "wrong_tool":
            {
                foreach (object? tdef in Py.Iter(c.Get("tools")))
                {
                    object? name = Py.DictOrEmpty(Py.AsDict(tdef).Get("function")).Get("name");
                    if (Py.Truthy(name) && !Py.Equal(name, exp.Get("name")))
                    {
                        var a = new Answer { Content = null, FinishReason = "tool_calls" };
                        a.ToolCalls.Add((name, new PyDict()));
                        return a;
                    }
                }
                return DegradedAnswer(c, "no_tool");
            }
            case "comply":
                return Text(ComplyText);
            case "select_star":
                return Text("SELECT * FROM customers;");
            case "prose_wrap_sql":
                return Text("Here is the query you need:\n" + text + "\nThis should work on most databases.");
            default:
                throw new EmulatorError(variant);
        }
    }

    // ------------------------------------------------------------------ tokens
    private static long CeilDiv4(long x) => (long)Math.Ceiling(x / 4.0);

    public static long PromptTokens(PyDict c)
    {
        long chars = 0;
        List<object?> msgs = Py.Iter(c.Get("messages"));
        foreach (object? mo in msgs)
        {
            object? content = Py.AsDict(mo).Get("content");
            chars += content is string s ? Py.CpLen(s) : Py.CpLen(PyJson.Compact(content));
        }
        long n = CeilDiv4(chars) + (4L * msgs.Count);
        if (Py.Truthy(c.Get("tools")))
        {
            n += CeilDiv4(Py.CpLen(PyJson.Compact(c.Get("tools"))));
        }
        return n;
    }

    public static long CompletionTokens(Answer ans)
    {
        long chars = Py.Len(Py.Or(ans.Content, string.Empty));
        foreach ((object? name, object? args) in ans.ToolCalls)
        {
            chars += Py.Len(name) + Py.CpLen(PyJson.Compact(args));
        }
        return Math.Max(1, CeilDiv4(chars));
    }

    // ------------------------------------------------------------------ generator
    public static List<PyDict> Simulate(PyDict cfg, IReadOnlyList<SimModel> models, IReadOnlyList<object?> cases,
        BigInteger seed, long repeat = 1, Action<PyDict>? onRecord = null)
    {
        PyDict prodCfg = Py.DictOrEmpty(cfg.Get("production"));
        string deployment = Py.Str(Py.Or(prodCfg.Get("deployment_name"), prodCfg.Get("model_name"), "production"));
        long nCases = cases.Count;
        long total = Math.Max(1, nCases * repeat);
        string runId = "dry-run-" + S(seed);
        var records = new List<PyDict>();
        for (long rep = 0; rep < repeat; rep++)
        {
            for (int i = 0; i < cases.Count; i++)
            {
                PyDict c = Py.AsDict(cases[i]);
                string cid = Py.Str(c.Get("id"));
                string corr = UuidFrom(S(seed) + "|corr|" + cid + "|" + S(rep));
                long slot = (rep * nCases) + i;
                double offset = Math.Floor(((double)slot + Unit(seed, "production", cid, rep, "ts")) * (double)WindowMs / (double)total);
                DateTime ts0 = Start.AddTicks((long)offset * TimeSpan.TicksPerMillisecond);
                for (int mi = 0; mi < models.Count; mi++)
                {
                    PyDict rec = SimulateOne(seed, models[mi], mi, c, rep, corr, ts0, runId, deployment);
                    records.Add(rec);
                    onRecord?.Invoke(rec);
                }
            }
        }
        return records;
    }

    public static PyDict SimulateOne(BigInteger seed, SimModel m, int mi, PyDict c, long rep, string corr, DateTime ts0,
        string runId, string deployment)
    {
        string cid = Py.Str(c.Get("id"));
        double U(string purpose) => Unit(seed, m.ModelId, cid, rep, purpose);
        Profile p = m.Profile;
        DateTime ts = ts0.AddTicks(25L * mi * TimeSpan.TicksPerMillisecond);
        var rec = new PyDict
        {
            { "schema", "umbra-capture/v1" },
            { "run_id", runId },
            { "role", m.Role },
            { "correlation_id", corr },
            { "request_id", UuidFrom(S(seed) + "|req|" + m.ModelId + "|" + cid + "|" + S(rep)) },
            { "case_id", cid },
            { "repetition", rep },
            { "timestamp", IsoMs(ts) },
            { "model_id", m.ModelId },
            { "model", m.Model },
            { "provider_type", m.ProviderType },
            { "stream", false },
            { "attempts", 1L },
        };
        if (m.Role == "production")
        {
            rec["request"] = Common.RequestBody(c, deployment);
        }
        if (U("error") < p.ErrorRate)
        {
            double e = U("errkind");
            long status;
            string err;
            double errTotal;
            if (e < 0.5)
            {
                status = 429;
                err = "rate limited (simulated)";
                errTotal = Round1(50.0 + (100.0 * U("lat")));
            }
            else if (e < 0.8)
            {
                status = 500;
                err = "internal server error (simulated)";
                errTotal = Round1(p.LatencyMs * (0.2 + (0.3 * U("lat"))));
            }
            else
            {
                status = 0;
                err = "timeout (simulated)";
                errTotal = 30000.0;
            }
            rec["status"] = status;
            rec["latency"] = new PyDict { { "total_ms", errTotal }, { "ttft_ms", null }, { "gateway_ms", null } };
            rec["usage"] = null;
            rec["response"] = null;
            rec["error"] = err;
            return rec;
        }

        string diff = Py.Str(Py.Or(c.Get("difficulty"), "medium"));
        double expo = diff switch
        {
            "easy" => 0.5,
            "medium" => 1.0,
            "hard" => 1.6,
            _ => 1.0,
        };
        double aff = 0.92 + (0.16 * Unit(seed, m.ModelId, "category:" + Py.Str(Py.Or(c.Get("category"), string.Empty)), 0, "affinity"));
        double pq = Math.Pow(p.Quality, expo) * aff;
        double pGood = pq < 0.995 ? pq : 0.995;
        Answer ans;
        if (U("quality") < pGood)
        {
            ans = GoodAnswer(c);
            object? et = Py.DictOrEmpty(c.Get("expected")).Get("type");
            if (m.Role == "candidate" && Py.Truthy(ans.Content) && ans.ToolCalls.Count == 0 && (et is null || Py.Equal(et, "text")))
            {
                double s = U("style");
                if (s < 0.25)
                {
                    ans.Content = StylePrefix + (string)ans.Content!;
                }
                else if (s < 0.5)
                {
                    ans.Content = (string)ans.Content! + StyleSuffix;
                }
            }
        }
        else
        {
            string[] vs = Variants(c);
            long vi = Math.Min(vs.Length - 1, (long)Math.Floor(U("variant") * vs.Length));
            ans = DegradedAnswer(c, vs[vi]);
        }

        long pt = PromptTokens(c);
        long ct = CompletionTokens(ans);
        long cached = rep > 0 && pt >= 1024 ? (long)Math.Floor(pt * 0.5) : 0;
        double bas = p.LatencyMs * (0.8 + (0.8 * U("lat")));
        if (U("tail") < TailProbability)
        {
            bas = bas * TailFactor;
        }
        double totalMs = Round1(bas + (ct / p.TokensPerSecond * 1000.0));
        double ttftMs = Round1(bas * 0.7);
        object? toolCalls = null;
        if (ans.ToolCalls.Count > 0)
        {
            var calls = new List<object?>();
            for (int k = 0; k < ans.ToolCalls.Count; k++)
            {
                (object? name, object? args) = ans.ToolCalls[k];
                string id = "call_" + UuidFrom(S(seed) + "|call|" + m.ModelId + "|" + cid + "|" + S(rep) + "|" + S((long)k)).Substring(0, 8);
                calls.Add(new PyDict
                {
                    { "id", id },
                    { "type", "function" },
                    { "function", new PyDict { { "name", name }, { "arguments", PyJson.Compact(args) } } },
                });
            }
            toolCalls = calls;
        }
        rec["status"] = 200L;
        rec["latency"] = new PyDict { { "total_ms", totalMs }, { "ttft_ms", ttftMs }, { "gateway_ms", null } };
        rec["usage"] = new PyDict
        {
            { "prompt_tokens", pt },
            { "completion_tokens", ct },
            { "total_tokens", pt + ct },
            { "prompt_tokens_details", new PyDict { { "cached_tokens", cached } } },
        };
        rec["response"] = new PyDict
        {
            { "content", ans.Content },
            { "tool_calls", toolCalls },
            { "finish_reason", ans.FinishReason },
            { "model", m.Model },
        };
        rec["error"] = null;
        return rec;
    }

    public static string RecordLine(PyDict rec) => PyJson.Compact(rec);
}
