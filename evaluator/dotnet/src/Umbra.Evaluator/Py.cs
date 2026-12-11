using System.Collections;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Umbra.Evaluator;

/// <summary>Raised where the Python reference raises RuntimeError / ValueError (reported by the CLI, exit 2).</summary>
public class UmbraException : Exception
{
    public UmbraException(string message) : base(message)
    {
    }

    public UmbraException(string message, Exception inner) : base(message, inner)
    {
    }
}

/// <summary>Helpers reproducing the Python semantics the reference implementation relies on.</summary>
public static class Py
{
    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    /// <summary>UTF-8 without BOM, used for every file the evaluator writes.</summary>
    public static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);

    // Python str.isspace() code points (used by str.strip() without arguments).
    private const string PyWhitespace =
        "\t\n\u000B\u000C\r\u001C\u001D\u001E\u001F \u0085\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006" +
        "\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000";

    private static readonly char[] PyWhitespaceChars = PyWhitespace.ToCharArray();

    private static readonly Regex PyFloatSyntax = new(
        @"^[+-]?(?:(?:[0-9](?:_?[0-9])*)(?:\.(?:[0-9](?:_?[0-9])*)?)?|\.[0-9](?:_?[0-9])*)(?:[eE][+-]?[0-9](?:_?[0-9])*)?$",
        RegexOptions.CultureInvariant);

    private static readonly Regex PyIntSyntax = new(@"^[+-]?[0-9](?:_?[0-9])*$", RegexOptions.CultureInvariant);

    // ------------------------------------------------------------------ type tests
    public static bool IsNumber(object? v) =>
        v is int or long or double or float or decimal or short or byte or sbyte or ushort or uint or ulong;

    public static bool IsInteger(object? v) => v is int or long or short or byte or sbyte or ushort or uint or ulong;

    public static JsonMap? AsMap(object? v) => v as JsonMap;

    public static List<object?>? AsList(object? v) => v as List<object?>;

    /// <summary>Python truthiness.</summary>
    public static bool Truthy(object? v) => v switch
    {
        null => false,
        bool b => b,
        string s => s.Length > 0,
        double d => d != 0.0,
        float f => f != 0f,
        decimal m => m != 0m,
        int i => i != 0,
        long l => l != 0,
        IDictionary<string, object?> map => map.Count > 0,
        ICollection c => c.Count > 0,
        IEnumerable e => e.GetEnumerator().MoveNext(),
        _ => !IsInteger(v) || Convert.ToDecimal(v, CultureInfo.InvariantCulture) != 0m,
    };

    /// <summary>Python <c>a or b</c>.</summary>
    public static object? Or(object? a, object? b) => Truthy(a) ? a : b;

    /// <summary>Python <c>a or b or c</c>.</summary>
    public static object? Or(object? a, object? b, object? c) => Truthy(a) ? a : Truthy(b) ? b : c;

    /// <summary>Python <c>a or b or c or d</c>.</summary>
    public static object? Or(object? a, object? b, object? c, object? d) => Truthy(a) ? a : Or(b, c, d);

    /// <summary>Python <c>m.get(key)</c> on a value that may not be a dict (non-dicts yield null).</summary>
    public static object? Get(object? map, string key) => map is JsonMap m ? m.Get(key) : null;

    /// <summary>Python <c>m.get(key, fallback)</c>.</summary>
    public static object? GetOr(JsonMap? map, string key, object? fallback) =>
        map is not null && map.TryGetValue(key, out var v) ? v : fallback;

    public static bool Is(object? v, string s) => v is string x && string.Equals(x, s, StringComparison.Ordinal);

    // ------------------------------------------------------------------ conversions
    /// <summary>Python <c>float(v)</c>; throws <see cref="UmbraException"/> on TypeError/ValueError.</summary>
    public static double ToDouble(object? v)
    {
        if (TryToDouble(v, out double d))
        {
            return d;
        }
        throw new UmbraException($"could not convert {Repr(v)} to float");
    }

    public static bool TryToDouble(object? v, out double result)
    {
        switch (v)
        {
            case bool b:
                result = b ? 1.0 : 0.0;
                return true;
            case double d:
                result = d;
                return true;
            case float f:
                result = f;
                return true;
            case decimal m:
                result = (double)m;
                return true;
            case string s:
                return TryParsePyFloat(s, out result);
        }
        if (IsInteger(v))
        {
            result = Convert.ToDouble(v, CultureInfo.InvariantCulture);
            return true;
        }
        result = 0;
        return false;
    }

    private static bool TryParsePyFloat(string raw, out double result)
    {
        string s = Strip(raw);
        string low = s.ToLowerInvariant();
        switch (low)
        {
            case "inf":
            case "+inf":
            case "infinity":
            case "+infinity":
                result = double.PositiveInfinity;
                return true;
            case "-inf":
            case "-infinity":
                result = double.NegativeInfinity;
                return true;
            case "nan":
            case "+nan":
            case "-nan":
                result = double.NaN;
                return true;
        }
        if (!PyFloatSyntax.IsMatch(s))
        {
            result = 0;
            return false;
        }
        return double.TryParse(s.Replace("_", ""), NumberStyles.Float, CultureInfo.InvariantCulture, out result);
    }

    /// <summary>Python <c>int(v)</c>; throws <see cref="UmbraException"/> on TypeError/ValueError.</summary>
    public static long ToInt(object? v)
    {
        if (TryToInt(v, out long l))
        {
            return l;
        }
        throw new UmbraException($"invalid literal for int(): {Repr(v)}");
    }

    public static bool TryToInt(object? v, out long result)
    {
        switch (v)
        {
            case bool b:
                result = b ? 1 : 0;
                return true;
            case long l:
                result = l;
                return true;
            case int i:
                result = i;
                return true;
            case double d:
                return TryTruncate(d, out result);
            case float f:
                return TryTruncate(f, out result);
            case decimal m:
                return TryTruncate((double)m, out result);
            case string s:
            {
                string t = Strip(s);
                if (!PyIntSyntax.IsMatch(t))
                {
                    result = 0;
                    return false;
                }
                return long.TryParse(t.Replace("_", ""), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out result);
            }
        }
        if (IsInteger(v))
        {
            try
            {
                result = Convert.ToInt64(v, CultureInfo.InvariantCulture);
                return true;
            }
            catch (OverflowException)
            {
            }
        }
        result = 0;
        return false;
    }

    private static bool TryTruncate(double d, out long result)
    {
        if (double.IsNaN(d) || double.IsInfinity(d) || Math.Abs(d) >= 9.2e18)
        {
            result = 0;
            return false;
        }
        result = (long)Math.Truncate(d);
        return true;
    }

    /// <summary>Python <c>min(a, b)</c> for floats (returns <paramref name="a"/> unless <c>b &lt; a</c>; NaN-faithful).</summary>
    public static double Min(double a, double b) => b < a ? b : a;

    /// <summary>Python <c>max(a, b)</c> for floats (returns <paramref name="a"/> unless <c>b &gt; a</c>; NaN-faithful).</summary>
    public static double Max(double a, double b) => b > a ? b : a;

    // ------------------------------------------------------------------ strings
    /// <summary>Length in Unicode code points (Python <c>len(str)</c>).</summary>
    public static int Len(string s)
    {
        int n = s.Length;
        for (int i = 0; i < s.Length - 1; i++)
        {
            if (char.IsHighSurrogate(s[i]) && char.IsLowSurrogate(s[i + 1]))
            {
                n--;
                i++;
            }
        }
        return n;
    }

    /// <summary>UTF-16 index of code point <paramref name="cp"/> (clamped to the string length).</summary>
    public static int CharIndex(string s, int cp)
    {
        int i = 0;
        int n = 0;
        while (i < s.Length && n < cp)
        {
            i += char.IsHighSurrogate(s[i]) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]) ? 2 : 1;
            n++;
        }
        return i;
    }

    /// <summary>Python <c>s[start:end]</c> with non-negative code-point indices (<c>end</c> null = to the end).</summary>
    public static string Slice(string s, int start, int? end = null)
    {
        int a = CharIndex(s, Math.Max(0, start));
        int b = end is null ? s.Length : CharIndex(s, Math.Max(0, end.Value));
        return b <= a ? "" : s.Substring(a, b - a);
    }

    /// <summary>Python <c>str.strip()</c> (Unicode whitespace).</summary>
    public static string Strip(string s) => s.Trim(PyWhitespaceChars);

    /// <summary>Python <c>str.splitlines()</c>.</summary>
    public static List<string> SplitLines(string s)
    {
        var lines = new List<string>();
        int start = 0;
        int i = 0;
        while (i < s.Length)
        {
            char c = s[i];
            bool brk = c is '\n' or '\r' or '\u000B' or '\u000C' or '\u001C' or '\u001D' or '\u001E' or '\u0085' or '\u2028' or '\u2029';
            if (!brk)
            {
                i++;
                continue;
            }
            lines.Add(s.Substring(start, i - start));
            i += c == '\r' && i + 1 < s.Length && s[i + 1] == '\n' ? 2 : 1;
            start = i;
        }
        if (start < s.Length)
        {
            lines.Add(s.Substring(start));
        }
        return lines;
    }

    /// <summary>Python <c>Path.read_text(encoding="utf-8")</c>: strict UTF-8 (BOM kept) with universal newlines.</summary>
    public static string ReadText(string path)
    {
        string text = DecodeUtf8(File.ReadAllBytes(path));
        return text.Replace("\r\n", "\n").Replace('\r', '\n');
    }

    /// <summary>Python <c>bytes.decode("utf-8")</c> (strict, BOM kept, no newline translation).</summary>
    public static string DecodeUtf8(byte[] bytes)
    {
        try
        {
            return StrictUtf8.GetString(bytes);
        }
        catch (DecoderFallbackException e)
        {
            throw new UmbraException("'utf-8' codec can't decode the input: " + e.Message, e);
        }
    }

    public static string Sha256Hex(string text) =>
        Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(text))).ToLowerInvariant();

    // ------------------------------------------------------------------ str() / repr()
    /// <summary>Python <c>str(v)</c>.</summary>
    public static string Str(object? v) => v is string s ? s : Repr(v);

    /// <summary>Python <c>repr(v)</c> for the JSON-like value model.</summary>
    public static string Repr(object? v)
    {
        switch (v)
        {
            case null:
                return "None";
            case bool b:
                return b ? "True" : "False";
            case string s:
                return ReprString(s);
            case double d:
                return FloatRepr(d);
            case float f:
                return FloatRepr(f);
            case decimal m:
                return FloatRepr((double)m);
            case IDictionary<string, object?> map:
                return "{" + string.Join(", ", map.Select(kv => ReprString(kv.Key) + ": " + Repr(kv.Value))) + "}";
            case IEnumerable e when !IsInteger(v):
                return "[" + string.Join(", ", e.Cast<object?>().Select(Repr)) + "]";
        }
        if (IsInteger(v))
        {
            return Convert.ToString(v, CultureInfo.InvariantCulture) ?? "";
        }
        return Convert.ToString(v, CultureInfo.InvariantCulture) ?? "";
    }

    private static string ReprString(string s)
    {
        char q = s.Contains('\'') && !s.Contains('"') ? '"' : '\'';
        var sb = new StringBuilder();
        sb.Append(q);
        foreach (char c in s)
        {
            if (c == q || c == '\\')
            {
                sb.Append('\\').Append(c);
            }
            else if (c == '\n')
            {
                sb.Append("\\n");
            }
            else if (c == '\r')
            {
                sb.Append("\\r");
            }
            else if (c == '\t')
            {
                sb.Append("\\t");
            }
            else if (c < 0x20 || c == 0x7f)
            {
                sb.Append("\\x").Append(((int)c).ToString("x2", CultureInfo.InvariantCulture));
            }
            else
            {
                sb.Append(c);
            }
        }
        sb.Append(q);
        return sb.ToString();
    }

    /// <summary>Python <c>repr(float)</c>: shortest round-trip digits, exponent form outside [1e-4, 1e16).</summary>
    public static string FloatRepr(double d)
    {
        if (double.IsNaN(d))
        {
            return "nan";
        }
        if (double.IsPositiveInfinity(d))
        {
            return "inf";
        }
        if (double.IsNegativeInfinity(d))
        {
            return "-inf";
        }
        if (d == 0)
        {
            return double.IsNegative(d) ? "-0.0" : "0.0";
        }
        var (neg, digits, pointPos) = Canonical.Decompose(d);
        int exp = pointPos - 1;
        string sign = neg ? "-" : "";
        if (exp >= -4 && exp < 16)
        {
            string plain;
            if (pointPos <= 0)
            {
                plain = "0." + new string('0', -pointPos) + digits;
            }
            else if (pointPos >= digits.Length)
            {
                plain = digits + new string('0', pointPos - digits.Length) + ".0";
            }
            else
            {
                plain = digits.Substring(0, pointPos) + "." + digits.Substring(pointPos);
            }
            return sign + plain;
        }
        string mant = digits.Length == 1 ? digits : digits.Substring(0, 1) + "." + digits.Substring(1);
        string es = Math.Abs(exp).ToString("00", CultureInfo.InvariantCulture);
        return sign + mant + "e" + (exp < 0 ? "-" : "+") + es;
    }
}
