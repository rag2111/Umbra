using System.Collections;
using System.Globalization;
using System.Text;

namespace Umbra.Evaluator;

/// <summary>Orders strings by Unicode code point (Python <c>sorted()</c> on <c>str</c>).</summary>
public sealed class CodePointComparer : IComparer<string>
{
    public static readonly CodePointComparer Instance = new();

    public int Compare(string? x, string? y)
    {
        if (ReferenceEquals(x, y))
        {
            return 0;
        }
        if (x is null)
        {
            return -1;
        }
        if (y is null)
        {
            return 1;
        }
        int n = Math.Min(x.Length, y.Length);
        for (int i = 0; i < n; i++)
        {
            char a = x[i];
            char b = y[i];
            if (a == b)
            {
                continue;
            }
            return Fix(a) - Fix(b);
        }
        return x.Length - y.Length;
    }

    // Surrogates (D800-DFFF) encode code points above U+FFFF: move them above E000-FFFF.
    private static int Fix(char c)
    {
        if (c >= 0xD800 && c <= 0xDFFF)
        {
            return c + 0x2000;
        }
        if (c >= 0xE000)
        {
            return c - 0x800;
        }
        return c;
    }
}

/// <summary>Canonical number formatting, rounding and JSON writing (SPEC §2, Python <c>canonical.py</c>).</summary>
public static class Canonical
{
    public const string WS = " \t\n\r\f\v";

    private static readonly char[] WsChars = WS.ToCharArray();

    public const int DpScore = 4;
    public const int DpMs = 1;
    public const int DpTokens = 2;
    public const int DpCost = 8;
    public const int DpCost1K = 6;
    public const int DpMoney = 2;

    /// <summary>Shortest round-trip digits of a finite non-zero double: (negative, digits, decimal point position).</summary>
    internal static (bool Neg, string Digits, int PointPos) Decompose(double value)
    {
        string r = value.ToString("R", CultureInfo.InvariantCulture);
        bool neg = r.StartsWith('-');
        if (neg)
        {
            r = r.Substring(1);
        }
        int exp = 0;
        int ePos = r.IndexOfAny(new[] { 'E', 'e' });
        string mant = r;
        if (ePos >= 0)
        {
            exp = int.Parse(r.Substring(ePos + 1), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
            mant = r.Substring(0, ePos);
        }
        int dot = mant.IndexOf('.');
        string intPart = dot >= 0 ? mant.Substring(0, dot) : mant;
        string frac = dot >= 0 ? mant.Substring(dot + 1) : "";
        string digits = intPart + frac;
        int pointPos = intPart.Length + exp;
        int lead = 0;
        while (lead < digits.Length - 1 && digits[lead] == '0')
        {
            lead++;
        }
        digits = digits.Substring(lead);
        pointPos -= lead;
        digits = digits.TrimEnd('0');
        if (digits.Length == 0)
        {
            digits = "0";
        }
        return (neg, digits, pointPos);
    }

    /// <summary>Round half away from zero on the shortest round-trip decimal representation (SPEC §2.1).</summary>
    public static double? Rnd(double? value, int places)
    {
        if (value is null)
        {
            return null;
        }
        double v = value.Value;
        if (double.IsNaN(v) || double.IsInfinity(v))
        {
            return null;
        }
        if (v == 0)
        {
            return 0.0;
        }
        if (Math.Abs(v) >= 1e27)
        {
            // every double this large is an integer: rounding to places >= 0 is the identity
            return v;
        }
        if (Math.Abs(v) < 1e-27)
        {
            return 0.0;
        }
        decimal d = decimal.Parse(v.ToString("R", CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture);
        decimal q = Math.Round(d, places, MidpointRounding.AwayFromZero);
        double f = double.Parse(q.ToString(CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture);
        if (f == 0)
        {
            f = 0.0;
        }
        return f;
    }

    public static double? R4(double? v) => Rnd(v, DpScore);

    /// <summary>Plain decimal notation, no exponent, trailing zeros removed, integral values without ".0" (SPEC §2.3).</summary>
    public static string FmtNum(object value) => value switch
    {
        bool b => b ? "true" : "false",
        double d => FmtDouble(d),
        float f => FmtDouble(f),
        decimal m => FmtDouble((double)m),
        _ => Convert.ToString(value, CultureInfo.InvariantCulture) ?? "",
    };

    public static string FmtDouble(double value)
    {
        if (double.IsNaN(value) || double.IsInfinity(value))
        {
            return "null";
        }
        if (value == 0)
        {
            return "0";
        }
        var (neg, digits, pointPos) = Decompose(value);
        string s;
        if (pointPos <= 0)
        {
            s = "0." + new string('0', -pointPos) + digits;
        }
        else if (pointPos >= digits.Length)
        {
            s = digits + new string('0', pointPos - digits.Length);
        }
        else
        {
            s = digits.Substring(0, pointPos) + "." + digits.Substring(pointPos);
        }
        if (s.Contains('.'))
        {
            s = s.TrimEnd('0').TrimEnd('.');
        }
        if (s.Length == 0 || s == "0")
        {
            return "0";
        }
        return neg ? "-" + s : s;
    }

    /// <summary>JSON string literal with the escaping of SPEC §2.4.</summary>
    public static string JsonStr(string s)
    {
        var sb = new StringBuilder(s.Length + 2);
        AppendJsonStr(sb, s);
        return sb.ToString();
    }

    private static void AppendJsonStr(StringBuilder sb, string s)
    {
        sb.Append('"');
        foreach (char ch in s)
        {
            switch (ch)
            {
                case '"':
                    sb.Append("\\\"");
                    break;
                case '\\':
                    sb.Append("\\\\");
                    break;
                case '\n':
                    sb.Append("\\n");
                    break;
                case '\r':
                    sb.Append("\\r");
                    break;
                case '\t':
                    sb.Append("\\t");
                    break;
                case '\b':
                    sb.Append("\\b");
                    break;
                case '\f':
                    sb.Append("\\f");
                    break;
                default:
                    if (ch < 0x20)
                    {
                        sb.Append("\\u").Append(((int)ch).ToString("x4", CultureInfo.InvariantCulture));
                    }
                    else
                    {
                        sb.Append(ch);
                    }
                    break;
            }
        }
        sb.Append('"');
    }

    /// <summary>Canonical JSON: sorted keys, 2-space indent, or compact when <paramref name="indent"/> is null.</summary>
    public static string Dumps(object? obj, int? indent = 2)
    {
        var sb = new StringBuilder();
        Write(obj, sb, indent, 0);
        return sb.ToString();
    }

    /// <summary>Compact canonical JSON (sorted keys, no whitespace) used for hashing and display.</summary>
    public static string Compact(object? obj) => Dumps(obj, null);

    private static void Write(object? obj, StringBuilder sb, int? indent, int level)
    {
        switch (obj)
        {
            case null:
                sb.Append("null");
                return;
            case bool b:
                sb.Append(b ? "true" : "false");
                return;
            case string s:
                AppendJsonStr(sb, s);
                return;
            case double d:
                sb.Append(FmtDouble(d));
                return;
            case float f:
                sb.Append(FmtDouble(f));
                return;
            case decimal m:
                sb.Append(FmtDouble((double)m));
                return;
            case IDictionary<string, object?> map:
                WriteMap(map.Select(kv => new KeyValuePair<string, object?>(kv.Key, kv.Value)).ToList(), sb, indent, level);
                return;
            case IDictionary dict:
            {
                var items = new List<KeyValuePair<string, object?>>();
                foreach (DictionaryEntry de in dict)
                {
                    items.Add(new KeyValuePair<string, object?>(Convert.ToString(de.Key, CultureInfo.InvariantCulture) ?? "", de.Value));
                }
                WriteMap(items, sb, indent, level);
                return;
            }
        }
        if (Py.IsInteger(obj))
        {
            sb.Append(Convert.ToString(obj, CultureInfo.InvariantCulture));
            return;
        }
        if (obj is IEnumerable seq)
        {
            WriteList(seq.Cast<object?>().ToList(), sb, indent, level);
            return;
        }
        throw new UmbraException($"not JSON serialisable: {obj.GetType().Name}");
    }

    private static void WriteMap(List<KeyValuePair<string, object?>> items, StringBuilder sb, int? indent, int level)
    {
        if (items.Count == 0)
        {
            sb.Append("{}");
            return;
        }
        items.Sort((a, b) => CodePointComparer.Instance.Compare(a.Key, b.Key));
        if (indent is null)
        {
            sb.Append('{');
            for (int i = 0; i < items.Count; i++)
            {
                if (i > 0)
                {
                    sb.Append(',');
                }
                AppendJsonStr(sb, items[i].Key);
                sb.Append(':');
                Write(items[i].Value, sb, indent, level + 1);
            }
            sb.Append('}');
            return;
        }
        string pad = new(' ', indent.Value * (level + 1));
        sb.Append("{\n");
        for (int i = 0; i < items.Count; i++)
        {
            if (i > 0)
            {
                sb.Append(",\n");
            }
            sb.Append(pad);
            AppendJsonStr(sb, items[i].Key);
            sb.Append(": ");
            Write(items[i].Value, sb, indent, level + 1);
        }
        sb.Append('\n').Append(' ', indent.Value * level).Append('}');
    }

    private static void WriteList(List<object?> items, StringBuilder sb, int? indent, int level)
    {
        if (items.Count == 0)
        {
            sb.Append("[]");
            return;
        }
        if (indent is null)
        {
            sb.Append('[');
            for (int i = 0; i < items.Count; i++)
            {
                if (i > 0)
                {
                    sb.Append(',');
                }
                Write(items[i], sb, indent, level + 1);
            }
            sb.Append(']');
            return;
        }
        string pad = new(' ', indent.Value * (level + 1));
        sb.Append("[\n");
        for (int i = 0; i < items.Count; i++)
        {
            if (i > 0)
            {
                sb.Append(",\n");
            }
            sb.Append(pad);
            Write(items[i], sb, indent, level + 1);
        }
        sb.Append('\n').Append(' ', indent.Value * level).Append(']');
    }

    /// <summary>Maps A-Z to a-z only (SPEC §2.6).</summary>
    public static string AsciiLower(string s)
    {
        bool any = false;
        foreach (char c in s)
        {
            if (c >= 'A' && c <= 'Z')
            {
                any = true;
                break;
            }
        }
        if (!any)
        {
            return s;
        }
        var arr = s.ToCharArray();
        for (int i = 0; i < arr.Length; i++)
        {
            if (arr[i] >= 'A' && arr[i] <= 'Z')
            {
                arr[i] = (char)(arr[i] + 32);
            }
        }
        return new string(arr);
    }

    public static string StripWs(string s) => s.Trim(WsChars);

    /// <summary>First <paramref name="limit"/> code points + "…[truncated]" when longer.</summary>
    public static string? Truncate(string? s, int limit)
    {
        if (s is null)
        {
            return null;
        }
        if (Py.Len(s) <= limit)
        {
            return s;
        }
        return Py.Slice(s, 0, limit) + "…[truncated]";
    }
}
