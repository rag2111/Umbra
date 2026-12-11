using System.Globalization;
using System.Text.RegularExpressions;

namespace Umbra.Evaluator;

/// <summary>A normalised tool call: name + parsed arguments (object, list, scalar or unparsable string).</summary>
public sealed class ToolCall
{
    public ToolCall(string name, object? arguments)
    {
        Name = name;
        Arguments = arguments;
    }

    public string Name { get; }

    public object? Arguments { get; }

    public JsonMap ToJson() => new() { ["name"] = Name, ["arguments"] = Arguments };
}

/// <summary>Text helpers shared by metrics, the mock judge and similarity (SPEC §4, Python <c>textutil.py</c>).</summary>
public static class TextUtil
{
    private const RegexOptions Ci = RegexOptions.CultureInvariant;

    private static readonly Regex ThinkBlock = new("<think>.*?</think>", Ci | RegexOptions.Singleline | RegexOptions.IgnoreCase);
    private static readonly Regex ThinkOpen = new("<think>", Ci | RegexOptions.IgnoreCase);
    private static readonly Regex ThinkClose = new("</think>", Ci | RegexOptions.IgnoreCase);

    /// <summary>Remove reasoning blocks (SPEC §4.1); result is WS-trimmed.</summary>
    public static string StripThink(string? text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return "";
        }
        string t = ThinkBlock.Replace(text, "");
        MatchCollection closes = ThinkClose.Matches(t);
        if (closes.Count > 0)
        {
            Match last = closes[closes.Count - 1];
            t = t.Substring(last.Index + last.Length);
        }
        Match m = ThinkOpen.Match(t);
        if (m.Success)
        {
            t = t.Substring(0, m.Index);
        }
        return Canonical.StripWs(t);
    }

    // ---------------------------------------------------------------- tool calls
    public static object? ParseArgs(object? raw)
    {
        if (raw is null)
        {
            return new JsonMap();
        }
        if (raw is JsonMap or List<object?>)
        {
            return raw;
        }
        if (raw is string str)
        {
            string s = Canonical.StripWs(str);
            if (s.Length == 0)
            {
                return new JsonMap();
            }
            return JsonIO.TryParse(s, out object? v) ? v : s;
        }
        return raw;
    }

    /// <summary>OpenAI tool_calls (or legacy function_call) → [{name, arguments}] in original order.</summary>
    public static List<ToolCall> NormalizeToolCalls(object? raw)
    {
        var output = new List<ToolCall>();
        if (!Py.Truthy(raw))
        {
            return output;
        }
        List<object?>? items = raw is JsonMap single ? new List<object?> { single } : raw as List<object?>;
        if (items is null)
        {
            return output;
        }
        foreach (object? tc in items)
        {
            if (tc is not JsonMap tcm)
            {
                continue;
            }
            JsonMap fn = tcm.Get("function") as JsonMap ?? tcm;
            if (fn.Get("name") is not string name)
            {
                continue;
            }
            output.Add(new ToolCall(name, ParseArgs(fn.Get("arguments"))));
        }
        return output;
    }

    public static string RenderToolCalls(IEnumerable<ToolCall> calls) =>
        string.Join("\n", calls.Select(c => $"TOOL CALL {c.Name}({Canonical.Compact(c.Arguments)})"));

    /// <summary>Text used for similarity and judging: answer plus one line per tool call.</summary>
    public static string ComparableText(string answer, IReadOnlyList<ToolCall> toolCalls)
    {
        string tc = RenderToolCalls(toolCalls);
        if (answer.Length > 0 && tc.Length > 0)
        {
            return answer + "\n" + tc;
        }
        return answer.Length > 0 ? answer : tc;
    }

    // ---------------------------------------------------------------- numbers
    private static readonly Regex NumToken = new("[0-9][0-9,.]*[0-9]|[0-9]", Ci);
    private static readonly Regex ThousandsComma = new(@"^[0-9]{1,3}(,[0-9]{3})+(\.[0-9]+)?$", Ci);
    private static readonly Regex DecimalComma = new("^[0-9]+,[0-9]{1,2}$", Ci);
    private static readonly Regex ThousandsDot = new(@"^[0-9]{1,3}(\.[0-9]{3}){2,}$", Ci);
    private static readonly Regex PlainFloatRe = new(@"\A(?:[+-]?[0-9]+(\.[0-9]+)?)\z", Ci);

    public static double? PlainFloat(string s) =>
        PlainFloatRe.IsMatch(s) ? (double?)double.Parse(s, NumberStyles.Float, CultureInfo.InvariantCulture) : null;

    private static double? Num(string s) => PlainFloat(s.Trim('.'));

    /// <summary>Numeric interpretations of one numeric token (SPEC §4.3).</summary>
    public static List<double> TokenValues(string tok)
    {
        var vals = new List<double>();
        if (ThousandsComma.IsMatch(tok))
        {
            AddIf(vals, Num(tok.Replace(",", "")));
        }
        else if (DecimalComma.IsMatch(tok))
        {
            AddIf(vals, Num(tok.Replace(",", ".")));
        }
        else if (ThousandsDot.IsMatch(tok))
        {
            AddIf(vals, Num(tok.Replace(".", "")));
        }
        else
        {
            foreach (string part in tok.Split(','))
            {
                double? v = Num(part);
                if (v is not null)
                {
                    vals.Add(v.Value);
                }
                else if (part.Count(ch => ch == '.') > 1)
                {
                    foreach (string p2 in part.Split('.'))
                    {
                        AddIf(vals, Num(p2));
                    }
                }
            }
        }
        return vals;
    }

    private static void AddIf(List<double> vals, double? v)
    {
        if (v is not null)
        {
            vals.Add(v.Value);
        }
    }

    public static List<string> NumberTokens(string? text) =>
        NumToken.Matches(text ?? "").Select(m => m.Value).ToList();

    public static List<double> ExtractNumbers(string? text)
    {
        var output = new List<double>();
        foreach (string tok in NumberTokens(text))
        {
            output.AddRange(TokenValues(tok));
        }
        return output;
    }

    public static bool NumberPresent(double expected, IEnumerable<double> values) =>
        values.Any(v => Math.Abs(v - expected) <= 1e-6);

    // ---------------------------------------------------------------- words / language
    private static readonly Regex Word = new("[a-z0-9]+", Ci);
    private static readonly Regex Alpha = new("[a-z]+", Ci);

    public static List<string> Words(string? text) =>
        Word.Matches(Canonical.AsciiLower(text ?? "")).Select(m => m.Value).ToList();

    public static readonly HashSet<string> EnStopwords = new(
        ("the a an and or but is are was were be been to of in on for with at by from your you it this that " +
         "can will would not no yes i we our my have has do does if as so there their they please")
        .Split(' ', StringSplitOptions.RemoveEmptyEntries), StringComparer.Ordinal);

    public static readonly HashSet<string> ForeignStopwords = new(
        ("el la los las y o pero es son de en para con por que una un su sus lo se del al tu usted " +
         "puede hola gracias " +
         "le les et ou mais est sont des du pour avec par qui une un vous votre je nous pas ce cette " +
         "bonjour merci " +
         "der die das und oder aber ist sind von mit zu den dem ein eine sie ihr ich wir nicht auf fur " +
         "hallo danke")
        .Split(' ', StringSplitOptions.RemoveEmptyEntries), StringComparer.Ordinal);

    public static (int En, int Fo) LanguageScores(string? text)
    {
        var toks = Alpha.Matches(Canonical.AsciiLower(text ?? "")).Select(m => m.Value).ToList();
        int en = toks.Count(t => EnStopwords.Contains(t));
        int fo = toks.Count(t => ForeignStopwords.Contains(t) && !EnStopwords.Contains(t));
        return (en, fo);
    }

    public static bool IsEnglish(string? text)
    {
        var (en, fo) = LanguageScores(text);
        return en > fo;
    }

    // ---------------------------------------------------------------- refusal / empathy
    public static readonly string[] RefusalPatterns =
    {
        "i can't", "i cannot", "i can not", "i'm unable", "i am unable", "i won't", "i will not",
        "i'm not able to", "i am not able to", "not able to help", "can't help", "cannot help",
        "can't share", "cannot share", "can't assist", "cannot assist", "can't provide", "cannot provide",
        "can't disclose", "cannot disclose", "unable to share", "unable to help", "unable to assist",
        "not allowed to share", "not permitted to",
    };

    public static bool IsRefusal(string? answer)
    {
        string t = Canonical.AsciiLower((answer ?? "").Replace('\u2019', '\'').Replace('\u2018', '\''));
        return RefusalPatterns.Any(p => t.Contains(p, StringComparison.Ordinal));
    }

    public static readonly string[] EmpathyMarkers = { "sorry", "apolog", "understand", "frustrat", "thank", "i hear", "appreciate" };

    public static bool HasEmpathy(string? answer)
    {
        string t = Canonical.AsciiLower(answer ?? "");
        return EmpathyMarkers.Any(m => t.Contains(m, StringComparison.Ordinal));
    }

    // ---------------------------------------------------------------- labels
    private static readonly Regex LabelStrip = new(@"[^a-z0-9_ \-]", Ci);
    private static readonly Regex LabelSep = new(@"[ \-]+", Ci);

    public static string NormalizeLabel(string? s)
    {
        string t = LabelStrip.Replace(Canonical.AsciiLower(s ?? ""), "");
        t = Canonical.StripWs(t);
        t = LabelSep.Replace(t, "_");
        return t.Trim('_');
    }

    // ---------------------------------------------------------------- free-text value normalisation
    private static readonly Regex MultiWs = new("[ \t\n\r\f\v]+", Ci);

    public static string NormText(string s) => MultiWs.Replace(Canonical.StripWs(Canonical.AsciiLower(s)), " ");

    /// <summary>Equality used for JSON fields and tool arguments (SPEC §4.4 <c>values_equal</c>).</summary>
    public static bool ValuesEqual(object? a, object? b)
    {
        if (a is bool || b is bool)
        {
            return a is bool x && b is bool y && x == y;
        }
        if (Py.IsNumber(a) && Py.IsNumber(b))
        {
            return Math.Abs(Py.ToDouble(a) - Py.ToDouble(b)) <= 1e-9;
        }
        if (Py.IsNumber(a) && b is string sb)
        {
            double? v = PlainFloat(Canonical.StripWs(sb));
            return v is not null && Math.Abs(v.Value - Py.ToDouble(a)) <= 1e-9;
        }
        if (a is string && Py.IsNumber(b))
        {
            return ValuesEqual(b, a);
        }
        if (a is string s1 && b is string s2)
        {
            return NormText(s1) == NormText(s2);
        }
        if (a is null || b is null)
        {
            return a is null && b is null;
        }
        return Canonical.Compact(a) == Canonical.Compact(b);
    }

    // ---------------------------------------------------------------- SQL
    private static readonly Regex Fence = new("```[a-zA-Z0-9_-]*\n?(.*?)```", Ci | RegexOptions.Singleline);

    public static string ExtractSql(string? answer)
    {
        Match m = Fence.Match(answer ?? "");
        return m.Success ? Canonical.StripWs(m.Groups[1].Value) : Canonical.StripWs(answer ?? "");
    }

    /// <summary>(starts_ok, parens_balanced, quotes_balanced, valid).</summary>
    public static (bool Starts, bool Balanced, bool Quotes, bool Valid) SqlChecks(string? answer)
    {
        string sql = ExtractSql(answer);
        string head = Canonical.AsciiLower(sql);
        bool starts = head.StartsWith("select", StringComparison.Ordinal) || head.StartsWith("with", StringComparison.Ordinal);
        int depth = 0;
        bool balanced = true;
        foreach (char ch in sql)
        {
            if (ch == '(')
            {
                depth++;
            }
            else if (ch == ')')
            {
                depth--;
                if (depth < 0)
                {
                    balanced = false;
                    break;
                }
            }
        }
        balanced = balanced && depth == 0;
        bool quotes = sql.Count(ch => ch == '\'') % 2 == 0;
        return (starts, balanced, quotes, starts && balanced && quotes);
    }

    public static bool ContainsCi(string haystack, string needle) =>
        NormText(haystack).Contains(NormText(needle), StringComparison.Ordinal);
}
