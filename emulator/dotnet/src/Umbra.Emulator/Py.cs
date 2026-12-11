using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;

namespace Umbra.Emulator;

/// <summary>Reported as <c>error: &lt;message&gt;</c> with exit code 2 (Python: FileNotFoundError / RuntimeError / ValueError).</summary>
public sealed class EmulatorError : Exception
{
    public EmulatorError(string message) : base(message) { }

    public EmulatorError(string message, Exception inner) : base(message, inner) { }
}

/// <summary>Insertion-ordered string-keyed dictionary with Python <c>dict</c> semantics
/// (re-assigning an existing key keeps its position).</summary>
public sealed class PyDict : IEnumerable<KeyValuePair<string, object?>>
{
    private readonly List<string> _keys = new();
    private readonly Dictionary<string, object?> _map = new(StringComparer.Ordinal);

    public int Count => _keys.Count;

    public IReadOnlyList<string> Keys => _keys;

    public object? this[string key]
    {
        get => _map[key];
        set
        {
            if (!_map.ContainsKey(key))
            {
                _keys.Add(key);
            }
            _map[key] = value;
        }
    }

    public void Add(string key, object? value) => this[key] = value;

    public bool ContainsKey(string key) => _map.ContainsKey(key);

    /// <summary>Python <c>d.get(key)</c>: null when missing.</summary>
    public object? Get(string key) => _map.TryGetValue(key, out object? v) ? v : null;

    public bool Remove(string key)
    {
        if (!_map.Remove(key))
        {
            return false;
        }
        _keys.Remove(key);
        return true;
    }

    /// <summary>Shallow copy (Python <c>dict(d)</c>).</summary>
    public PyDict Copy()
    {
        var d = new PyDict();
        foreach (string k in _keys)
        {
            d[k] = _map[k];
        }
        return d;
    }

    public IEnumerator<KeyValuePair<string, object?>> GetEnumerator()
    {
        foreach (string k in _keys.ToList())
        {
            yield return new KeyValuePair<string, object?>(k, _map[k]);
        }
    }

    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
}

/// <summary>Python value-model helpers. Values are null, bool, long / BigInteger (int), double (float),
/// string, <see cref="List{T}"/> of object? (list) and <see cref="PyDict"/> (dict).</summary>
public static class Py
{
    private static readonly Regex IntLiteral = new(@"^[+-]?[0-9](?:_?[0-9])*\z", RegexOptions.CultureInvariant);

    private static readonly Regex FloatLiteral = new(
        @"^[+-]?(?:[0-9](?:_?[0-9])*(?:\.(?:[0-9](?:_?[0-9])*)?)?|\.[0-9](?:_?[0-9])*)(?:[eE][+-]?[0-9](?:_?[0-9])*)?\z",
        RegexOptions.CultureInvariant);

    public static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // ------------------------------------------------------------------ truthiness / or / str
    public static bool Truthy(object? o) => o switch
    {
        null => false,
        bool b => b,
        int i => i != 0,
        long l => l != 0,
        BigInteger bi => !bi.IsZero,
        double d => d != 0.0,
        string s => s.Length > 0,
        List<object?> list => list.Count > 0,
        PyDict dict => dict.Count > 0,
        _ => true,
    };

    /// <summary>Python <c>a or b or c</c>: the first truthy value, else the last one.</summary>
    public static object? Or(params object?[] values)
    {
        for (int i = 0; i < values.Length - 1; i++)
        {
            if (Truthy(values[i]))
            {
                return values[i];
            }
        }
        return values.Length == 0 ? null : values[values.Length - 1];
    }

    /// <summary>Python <c>str(o)</c>.</summary>
    public static string Str(object? o) => o switch
    {
        null => "None",
        string s => s,
        bool b => b ? "True" : "False",
        int i => i.ToString(CultureInfo.InvariantCulture),
        long l => l.ToString(CultureInfo.InvariantCulture),
        BigInteger bi => bi.ToString(CultureInfo.InvariantCulture),
        double d => PyFloat.Repr(d),
        List<object?> list => Repr(list),
        PyDict dict => Repr(dict),
        _ => o.ToString() ?? string.Empty,
    };

    /// <summary>Python <c>repr(o)</c> (strings quoted; containers recursive).</summary>
    public static string Repr(object? o) => o switch
    {
        string s => ReprString(s),
        List<object?> list => "[" + string.Join(", ", list.Select(Repr)) + "]",
        PyDict dict => "{" + string.Join(", ", dict.Select(kv => ReprString(kv.Key) + ": " + Repr(kv.Value))) + "}",
        _ => Str(o),
    };

    public static string ReprString(string s)
    {
        char quote = s.Contains('\'') && !s.Contains('"') ? '"' : '\'';
        var sb = new StringBuilder(s.Length + 2);
        sb.Append(quote);
        foreach (Rune r in s.EnumerateRunes())
        {
            int c = r.Value;
            if (c == quote || c == '\\')
            {
                sb.Append('\\').Append((char)c);
            }
            else if (c == '\t')
            {
                sb.Append("\\t");
            }
            else if (c == '\n')
            {
                sb.Append("\\n");
            }
            else if (c == '\r')
            {
                sb.Append("\\r");
            }
            else if (c < 0x20 || c == 0x7f)
            {
                sb.Append("\\x").Append(c.ToString("x2", CultureInfo.InvariantCulture));
            }
            else if (c >= 0x80 && !IsPrintable(r))
            {
                if (c <= 0xff)
                {
                    sb.Append("\\x").Append(c.ToString("x2", CultureInfo.InvariantCulture));
                }
                else if (c <= 0xffff)
                {
                    sb.Append("\\u").Append(c.ToString("x4", CultureInfo.InvariantCulture));
                }
                else
                {
                    sb.Append("\\U").Append(c.ToString("x8", CultureInfo.InvariantCulture));
                }
            }
            else
            {
                sb.Append(r.ToString());
            }
        }
        sb.Append(quote);
        return sb.ToString();
    }

    private static bool IsPrintable(Rune r)
    {
        switch (Rune.GetUnicodeCategory(r))
        {
            case UnicodeCategory.Control:
            case UnicodeCategory.Format:
            case UnicodeCategory.Surrogate:
            case UnicodeCategory.PrivateUse:
            case UnicodeCategory.OtherNotAssigned:
            case UnicodeCategory.LineSeparator:
            case UnicodeCategory.ParagraphSeparator:
            case UnicodeCategory.SpaceSeparator:
                return false;
            default:
                return true;
        }
    }

    // ------------------------------------------------------------------ numbers
    public static bool IsIntLike(object? o) => o is bool || o is int || o is long || o is BigInteger;

    public static bool IsNumber(object? o) => IsIntLike(o) || o is double;

    public static BigInteger ToBig(object? o) => o switch
    {
        bool b => b ? BigInteger.One : BigInteger.Zero,
        int i => new BigInteger(i),
        long l => new BigInteger(l),
        BigInteger bi => bi,
        _ => throw new InvalidOperationException("TypeError: not an int: " + TypeName(o)),
    };

    /// <summary>Normalises a Python int: long when it fits, else BigInteger.</summary>
    public static object IntObj(BigInteger b) =>
        b >= long.MinValue && b <= long.MaxValue ? (object)(long)b : b;

    /// <summary>Python <c>float(o)</c>.</summary>
    public static double ToFloat(object? o)
    {
        switch (o)
        {
            case double d:
                return d;
            case bool b:
                return b ? 1.0 : 0.0;
            case int i:
                return i;
            case long l:
                return BigToDouble(new BigInteger(l));
            case BigInteger bi:
                return BigToDouble(bi);
            case string s:
                if (TryParseFloat(s, out double v))
                {
                    return v;
                }
                throw new EmulatorError("could not convert string to float: " + ReprString(s));
            default:
                throw new InvalidOperationException("TypeError: float() argument must be a string or a real number, not '" + TypeName(o) + "'");
        }
    }

    /// <summary>Correctly rounded (half-even) int to double conversion, like Python.</summary>
    public static double BigToDouble(BigInteger b)
    {
        BigInteger a = BigInteger.Abs(b);
        if (a < (BigInteger.One << 53))
        {
            return (double)(long)b;
        }
        return double.Parse(b.ToString(CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture);
    }

    /// <summary>Python <c>int(str)</c> for base 10 (whitespace and digit underscores allowed).</summary>
    public static bool TryParseInt(string s, out BigInteger value)
    {
        string t = Strip(s);
        value = BigInteger.Zero;
        if (!IntLiteral.IsMatch(t))
        {
            return false;
        }
        value = BigInteger.Parse(t.Replace("_", string.Empty), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
        return true;
    }

    /// <summary>Python <c>float(str)</c>.</summary>
    public static bool TryParseFloat(string s, out double value)
    {
        string t = Strip(s);
        string low = AsciiLower(t);
        bool neg = low.StartsWith('-');
        string rest = low.StartsWith('-') || low.StartsWith('+') ? low.Substring(1) : low;
        if (rest == "inf" || rest == "infinity")
        {
            value = neg ? double.NegativeInfinity : double.PositiveInfinity;
            return true;
        }
        if (rest == "nan")
        {
            value = double.NaN;
            return true;
        }
        value = 0.0;
        if (!FloatLiteral.IsMatch(t))
        {
            return false;
        }
        value = ParseFloatLiteral(t.Replace("_", string.Empty));
        return true;
    }

    /// <summary>Parses an already validated decimal literal (<c>1.</c>, <c>.5</c>, <c>1e5</c> forms allowed).</summary>
    public static double ParseFloatLiteral(string t)
    {
        string sign = string.Empty;
        string body = t;
        if (body.StartsWith('+') || body.StartsWith('-'))
        {
            sign = body.Substring(0, 1);
            body = body.Substring(1);
        }
        if (body.StartsWith('.'))
        {
            body = "0" + body;
        }
        int dot = body.IndexOf('.');
        if (dot >= 0 && (dot + 1 == body.Length || body[dot + 1] < '0' || body[dot + 1] > '9'))
        {
            body = body.Substring(0, dot + 1) + "0" + body.Substring(dot + 1);
        }
        return double.Parse(sign + body, NumberStyles.Float, CultureInfo.InvariantCulture);
    }

    // ------------------------------------------------------------------ equality / containers
    /// <summary>Python <c>a == b</c>.</summary>
    public static bool Equal(object? a, object? b)
    {
        if (a is null || b is null)
        {
            return a is null && b is null;
        }
        if (IsNumber(a) && IsNumber(b))
        {
            if (a is double da && b is double db)
            {
                return da == db;
            }
            if (a is double d1)
            {
                return DoubleEqualsInt(d1, ToBig(b));
            }
            if (b is double d2)
            {
                return DoubleEqualsInt(d2, ToBig(a));
            }
            return ToBig(a) == ToBig(b);
        }
        if (a is string sa && b is string sb)
        {
            return string.Equals(sa, sb, StringComparison.Ordinal);
        }
        if (a is List<object?> la && b is List<object?> lb)
        {
            if (la.Count != lb.Count)
            {
                return false;
            }
            for (int i = 0; i < la.Count; i++)
            {
                if (!Equal(la[i], lb[i]))
                {
                    return false;
                }
            }
            return true;
        }
        if (a is PyDict pa && b is PyDict pb)
        {
            if (pa.Count != pb.Count)
            {
                return false;
            }
            foreach (KeyValuePair<string, object?> kv in pa)
            {
                if (!pb.ContainsKey(kv.Key) || !Equal(kv.Value, pb.Get(kv.Key)))
                {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    private static bool DoubleEqualsInt(double d, BigInteger i)
    {
        if (double.IsNaN(d) || double.IsInfinity(d) || Math.Floor(d) != d)
        {
            return false;
        }
        return new BigInteger(d) == i;
    }

    /// <summary>Python <c>list.index(v)</c>, -1 when absent.</summary>
    public static int IndexOf(IReadOnlyList<object?> list, object? v)
    {
        for (int i = 0; i < list.Count; i++)
        {
            if (Equal(list[i], v))
            {
                return i;
            }
        }
        return -1;
    }

    /// <summary>Python iteration over <c>(o or [])</c>: list items, dict keys, string code points.</summary>
    public static List<object?> Iter(object? o)
    {
        if (!Truthy(o))
        {
            return new List<object?>();
        }
        switch (o)
        {
            case List<object?> list:
                return new List<object?>(list);
            case PyDict dict:
                return dict.Keys.Select(k => (object?)k).ToList();
            case string s:
                return s.EnumerateRunes().Select(r => (object?)r.ToString()).ToList();
            default:
                throw new InvalidOperationException("TypeError: '" + TypeName(o) + "' object is not iterable");
        }
    }

    /// <summary>Python <c>(o or {})</c> used as a dict.</summary>
    public static PyDict DictOrEmpty(object? o)
    {
        if (!Truthy(o))
        {
            return new PyDict();
        }
        return o as PyDict ?? throw new InvalidOperationException("AttributeError: '" + TypeName(o) + "' object has no attribute 'get'");
    }

    /// <summary>Python <c>dict(o or {})</c> (shallow copy).</summary>
    public static PyDict DictCopy(object? o) => DictOrEmpty(o).Copy();

    public static PyDict AsDict(object? o) =>
        o as PyDict ?? throw new InvalidOperationException("AttributeError: '" + TypeName(o) + "' object has no attribute 'get'");

    /// <summary>Python <c>d[key]</c>.</summary>
    public static object? Require(PyDict d, string key)
    {
        if (!d.ContainsKey(key))
        {
            throw new InvalidOperationException("KeyError: " + ReprString(key));
        }
        return d[key];
    }

    /// <summary>Python <c>len(o)</c>.</summary>
    public static long Len(object? o) => o switch
    {
        string s => CpLen(s),
        List<object?> list => list.Count,
        PyDict dict => dict.Count,
        _ => throw new InvalidOperationException("TypeError: object of type '" + TypeName(o) + "' has no len()"),
    };

    public static string TypeName(object? o) => o switch
    {
        null => "NoneType",
        bool => "bool",
        int or long or BigInteger => "int",
        double => "float",
        string => "str",
        List<object?> _ => "list",
        PyDict _ => "dict",
        _ => o.GetType().Name,
    };

    /// <summary>Python <c>seq[:n]</c>.</summary>
    public static List<T> SliceHead<T>(IReadOnlyList<T> list, BigInteger n)
    {
        BigInteger count = list.Count;
        BigInteger take = n >= 0 ? BigInteger.Min(n, count) : BigInteger.Max(BigInteger.Zero, count + n);
        return list.Take((int)take).ToList();
    }

    // ------------------------------------------------------------------ text (code points, Python whitespace)
    /// <summary>Length in Unicode code points (Python <c>len(str)</c>).</summary>
    public static int CpLen(string s)
    {
        int n = 0;
        for (int i = 0; i < s.Length; i++)
        {
            if (char.IsHighSurrogate(s[i]) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]))
            {
                i++;
            }
            n++;
        }
        return n;
    }

    /// <summary>UTF-16 index of code point <paramref name="cp"/> (clamped to the string).</summary>
    public static int CpIndex(string s, long cp)
    {
        if (cp <= 0)
        {
            return 0;
        }
        int n = 0;
        int i = 0;
        while (i < s.Length && n < cp)
        {
            if (char.IsHighSurrogate(s[i]) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]))
            {
                i += 2;
            }
            else
            {
                i++;
            }
            n++;
        }
        return i;
    }

    /// <summary>Python <c>s[:n]</c> for n &gt;= 0.</summary>
    public static string HeadCp(string s, long n) => s.Substring(0, CpIndex(s, n));

    /// <summary>Python <c>f"{s:&lt;width}"</c>.</summary>
    public static string PadRightCp(string s, int width)
    {
        int len = CpLen(s);
        return len >= width ? s : s + new string(' ', width - len);
    }

    /// <summary>Python <c>f"{s:&gt;width}"</c>.</summary>
    public static string PadLeftCp(string s, int width)
    {
        int len = CpLen(s);
        return len >= width ? s : new string(' ', width - len) + s;
    }

    /// <summary>Python <c>str.isspace()</c> for one UTF-16 unit (no non-BMP whitespace exists).</summary>
    public static bool IsPySpace(char c) => c switch
    {
        ' ' or '\t' or '\n' or '\v' or '\f' or '\r' => true,
        '\u001c' or '\u001d' or '\u001e' or '\u001f' => true,
        '\u0085' or '\u00a0' or '\u1680' => true,
        >= '\u2000' and <= '\u200a' => true,
        '\u2028' or '\u2029' or '\u202f' or '\u205f' or '\u3000' => true,
        _ => false,
    };

    /// <summary>Python <c>str.strip()</c>.</summary>
    public static string Strip(string s)
    {
        int start = 0;
        int end = s.Length;
        while (start < end && IsPySpace(s[start]))
        {
            start++;
        }
        while (end > start && IsPySpace(s[end - 1]))
        {
            end--;
        }
        return s.Substring(start, end - start);
    }

    /// <summary>Python <c>str.rstrip()</c>.</summary>
    public static string RStrip(string s)
    {
        int end = s.Length;
        while (end > 0 && IsPySpace(s[end - 1]))
        {
            end--;
        }
        return s.Substring(0, end);
    }

    private static bool IsLineBreak(char c) => c switch
    {
        '\n' or '\r' or '\v' or '\f' or '\u001c' or '\u001d' or '\u001e' or '\u0085' or '\u2028' or '\u2029' => true,
        _ => false,
    };

    /// <summary>Python <c>str.splitlines()</c>.</summary>
    public static List<string> SplitLines(string s)
    {
        var result = new List<string>();
        int start = 0;
        int i = 0;
        while (i < s.Length)
        {
            char c = s[i];
            if (IsLineBreak(c))
            {
                result.Add(s.Substring(start, i - start));
                i += c == '\r' && i + 1 < s.Length && s[i + 1] == '\n' ? 2 : 1;
                start = i;
            }
            else
            {
                i++;
            }
        }
        if (start < s.Length)
        {
            result.Add(s.Substring(start));
        }
        return result;
    }

    /// <summary>ASCII-only lower-casing (A-Z to a-z).</summary>
    public static string AsciiLower(string s)
    {
        var chars = s.ToCharArray();
        for (int i = 0; i < chars.Length; i++)
        {
            if (chars[i] >= 'A' && chars[i] <= 'Z')
            {
                chars[i] = (char)(chars[i] + 32);
            }
        }
        return new string(chars);
    }

    // ------------------------------------------------------------------ files / paths
    /// <summary>Python <c>Path(p).read_text(encoding="utf-8")</c>: strict UTF-8, universal newlines.</summary>
    public static string ReadText(string path)
    {
        if (Directory.Exists(path))
        {
            throw new EmulatorError("[Errno 21] Is a directory: " + ReprString(path));
        }
        if (!File.Exists(path))
        {
            throw new EmulatorError("[Errno 2] No such file or directory: " + ReprString(path));
        }
        byte[] bytes = File.ReadAllBytes(path);
        string text;
        try
        {
            text = StrictUtf8.GetString(bytes);
        }
        catch (DecoderFallbackException e)
        {
            throw new EmulatorError("'utf-8' codec can't decode " + path + ": " + e.Message, e);
        }
        return text.Replace("\r\n", "\n").Replace('\r', '\n');
    }

    /// <summary>Python <c>str(Path(p))</c> normalisation (duplicate separators and "." parts removed).</summary>
    public static string PathStr(string p)
    {
        if (p.Length == 0)
        {
            return ".";
        }
        bool win = OperatingSystem.IsWindows();
        char sep = win ? '\\' : '/';
        string q = win ? p.Replace('/', '\\') : p;
        string prefix = string.Empty;
        if (win)
        {
            if (q.Length >= 2 && q[1] == ':')
            {
                prefix = q.Substring(0, 2);
                q = q.Substring(2);
            }
            if (q.StartsWith('\\'))
            {
                prefix += "\\";
            }
        }
        else if (q.StartsWith("//", StringComparison.Ordinal) && !q.StartsWith("///", StringComparison.Ordinal))
        {
            prefix = "//";
        }
        else if (q.StartsWith('/'))
        {
            prefix = "/";
        }
        IEnumerable<string> parts = q.Split(sep).Where(x => x.Length > 0 && x != ".");
        string joined = prefix + string.Join(sep.ToString(), parts);
        return joined.Length == 0 ? "." : joined;
    }

    public static void EnsureParentDirectory(string file)
    {
        string? dir = Path.GetDirectoryName(Path.GetFullPath(file));
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }
    }
}
