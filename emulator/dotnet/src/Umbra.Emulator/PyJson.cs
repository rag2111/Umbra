using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Numerics;
using System.Text;
using System.Text.Json;

namespace Umbra.Emulator;

/// <summary>Orders strings by Unicode code point (Python <c>sorted</c> on str), not by UTF-16 unit.</summary>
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
            if (a != b)
            {
                return Fix(a).CompareTo(Fix(b));
            }
        }
        return x.Length.CompareTo(y.Length);
    }

    private static int Fix(char c)
    {
        if (c >= '\uE000')
        {
            return c - 0x800;
        }
        if (c >= '\uD800')
        {
            return c + 0x2000;
        }
        return c;
    }
}

/// <summary>JSON parsing into the Python value model and the two Python JSON writers used by the emulator.</summary>
public static class PyJson
{
    private static readonly char[] FloatMarkers = { '.', 'e', 'E' };

    private static readonly JsonDocumentOptions ParseOptions = new()
    {
        AllowTrailingCommas = false,
        CommentHandling = JsonCommentHandling.Disallow,
        MaxDepth = 1000,
    };

    /// <summary>Python <c>json.loads</c>: key order kept, duplicate keys last-wins at the first position,
    /// integers as long / BigInteger, numbers with '.', 'e' or 'E' as double.</summary>
    public static object? Loads(string text)
    {
        try
        {
            using JsonDocument doc = JsonDocument.Parse(text, ParseOptions);
            return FromElement(doc.RootElement);
        }
        catch (JsonException e)
        {
            throw new EmulatorError(e.Message, e);
        }
        catch (InvalidOperationException e)
        {
            throw new EmulatorError(e.Message, e);
        }
        catch (ArgumentException e)
        {
            throw new EmulatorError(e.Message, e);
        }
    }

    private static object? FromElement(JsonElement e)
    {
        switch (e.ValueKind)
        {
            case JsonValueKind.Object:
                var dict = new PyDict();
                foreach (JsonProperty p in e.EnumerateObject())
                {
                    dict[p.Name] = FromElement(p.Value);
                }
                return dict;
            case JsonValueKind.Array:
                var list = new List<object?>();
                foreach (JsonElement item in e.EnumerateArray())
                {
                    list.Add(FromElement(item));
                }
                return list;
            case JsonValueKind.String:
                return e.GetString();
            case JsonValueKind.Number:
                return ParseNumber(e.GetRawText());
            case JsonValueKind.True:
                return true;
            case JsonValueKind.False:
                return false;
            default:
                return null;
        }
    }

    private static object ParseNumber(string raw)
    {
        if (raw.IndexOfAny(FloatMarkers) >= 0)
        {
            return double.Parse(raw, NumberStyles.Float, CultureInfo.InvariantCulture);
        }
        return Py.IntObj(BigInteger.Parse(raw, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture));
    }

    /// <summary>Python <c>compact</c> (SPEC §2.5): sorted keys (code point), no whitespace, plain numbers,
    /// raw non-ASCII.</summary>
    public static string Compact(object? o)
    {
        var sb = new StringBuilder();
        Write(sb, o, sortKeys: true, plainFloats: true, itemSep: ",", keySep: ":", ensureAscii: false);
        return sb.ToString();
    }

    /// <summary>Python <c>json.dumps(o, ensure_ascii=...)</c> with default separators and insertion order.</summary>
    public static string Dumps(object? o, bool ensureAscii = true)
    {
        var sb = new StringBuilder();
        Write(sb, o, sortKeys: false, plainFloats: false, itemSep: ", ", keySep: ": ", ensureAscii: ensureAscii);
        return sb.ToString();
    }

    private static void Write(StringBuilder sb, object? o, bool sortKeys, bool plainFloats, string itemSep, string keySep, bool ensureAscii)
    {
        switch (o)
        {
            case null:
                sb.Append("null");
                return;
            case bool b:
                sb.Append(b ? "true" : "false");
                return;
            case int i:
                sb.Append(i.ToString(CultureInfo.InvariantCulture));
                return;
            case long l:
                sb.Append(l.ToString(CultureInfo.InvariantCulture));
                return;
            case BigInteger bi:
                sb.Append(bi.ToString(CultureInfo.InvariantCulture));
                return;
            case double d:
                sb.Append(plainFloats ? PyFloat.Plain(d) : PyFloat.JsonRepr(d));
                return;
            case string s:
                WriteString(sb, s, ensureAscii);
                return;
            case PyDict dict:
            {
                IEnumerable<string> keys = sortKeys
                    ? dict.Keys.OrderBy(k => k, CodePointComparer.Instance).ToList()
                    : dict.Keys.ToList();
                sb.Append('{');
                bool first = true;
                foreach (string k in keys)
                {
                    if (!first)
                    {
                        sb.Append(itemSep);
                    }
                    first = false;
                    WriteString(sb, k, ensureAscii);
                    sb.Append(keySep);
                    Write(sb, dict[k], sortKeys, plainFloats, itemSep, keySep, ensureAscii);
                }
                sb.Append('}');
                return;
            }
            case List<object?> list:
            {
                sb.Append('[');
                for (int idx = 0; idx < list.Count; idx++)
                {
                    if (idx > 0)
                    {
                        sb.Append(itemSep);
                    }
                    Write(sb, list[idx], sortKeys, plainFloats, itemSep, keySep, ensureAscii);
                }
                sb.Append(']');
                return;
            }
            default:
                throw new InvalidOperationException("TypeError: Object of type " + o.GetType().Name + " is not JSON serializable");
        }
    }

    /// <summary>SPEC §2.4 escaping; with <paramref name="ensureAscii"/> every UTF-16 unit outside 0x20-0x7E is
    /// written as <c>\uXXXX</c> (Python <c>ensure_ascii=True</c>).</summary>
    public static void WriteString(StringBuilder sb, string s, bool ensureAscii)
    {
        sb.Append('"');
        foreach (char c in s)
        {
            switch (c)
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
                    if (c < '\u0020' || (ensureAscii && c > '\u007e'))
                    {
                        sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                    }
                    else
                    {
                        sb.Append(c);
                    }
                    break;
            }
        }
        sb.Append('"');
    }
}
