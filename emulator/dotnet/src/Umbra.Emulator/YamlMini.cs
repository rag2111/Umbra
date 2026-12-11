using System;
using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;

namespace Umbra.Emulator;

/// <summary>Port of <c>yamlmini.py</c>: block mappings, block lists, flow maps / lists, quoted and plain scalars,
/// comments. No anchors, aliases or multi-line scalars.</summary>
public static class YamlMini
{
    private static readonly Regex IntRe = new(@"^[-+]?[0-9]+$", RegexOptions.CultureInvariant);
    private static readonly Regex FloatRe = new(@"^[-+]?([0-9]+\.[0-9]*|\.[0-9]+|[0-9]+)([eE][-+]?[0-9]+)?$", RegexOptions.CultureInvariant);

    public static string StripComment(string line)
    {
        var sb = new StringBuilder(line.Length);
        char q = '\0';
        bool inQuote = false;
        for (int i = 0; i < line.Length; i++)
        {
            char ch = line[i];
            if (inQuote)
            {
                sb.Append(ch);
                if (ch == q && (q == '\'' || line[i - 1] != '\\'))
                {
                    inQuote = false;
                }
                continue;
            }
            if ((ch == '"' || ch == '\'') && (i == 0 || " \t:[{,-".IndexOf(line[i - 1]) >= 0))
            {
                inQuote = true;
                q = ch;
            }
            else if (ch == '#' && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t'))
            {
                break;
            }
            sb.Append(ch);
        }
        return Py.RStrip(sb.ToString());
    }

    public static object? Scalar(string text)
    {
        string s = Py.Strip(text);
        if (s.Length == 0)
        {
            return null;
        }
        if (s[0] == '"' && s.EndsWith('"') && s.Length >= 2)
        {
            string inner = s.Substring(1, s.Length - 2);
            return inner.Contains('\\') ? UnicodeEscape(Encoding.UTF8.GetBytes(inner)) : inner;
        }
        if (s[0] == '\'' && s.EndsWith('\'') && s.Length >= 2)
        {
            return s.Substring(1, s.Length - 2).Replace("''", "'");
        }
        switch (s)
        {
            case "null":
            case "~":
            case "Null":
            case "NULL":
                return null;
            case "true":
            case "True":
            case "TRUE":
                return true;
            case "false":
            case "False":
            case "FALSE":
                return false;
        }
        if (IntRe.IsMatch(s))
        {
            return Py.IntObj(BigInteger.Parse(s, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture));
        }
        if (FloatRe.IsMatch(s))
        {
            return Py.ParseFloatLiteral(s);
        }
        return s;
    }

    /// <summary>Python <c>bytes.decode("unicode_escape")</c> (non-escape bytes are Latin-1).</summary>
    public static string UnicodeEscape(byte[] b)
    {
        var sb = new StringBuilder(b.Length);
        int i = 0;
        while (i < b.Length)
        {
            byte c = b[i];
            if (c != (byte)'\\')
            {
                sb.Append((char)c);
                i++;
                continue;
            }
            if (i + 1 >= b.Length)
            {
                throw new EmulatorError("'unicodeescape' codec can't decode byte 0x5c in position " + i + ": \\ at end of string");
            }
            char e = (char)b[i + 1];
            i += 2;
            switch (e)
            {
                case '\n':
                    break;
                case '\\':
                    sb.Append('\\');
                    break;
                case '\'':
                    sb.Append('\'');
                    break;
                case '"':
                    sb.Append('"');
                    break;
                case 'b':
                    sb.Append('\b');
                    break;
                case 'f':
                    sb.Append('\f');
                    break;
                case 't':
                    sb.Append('\t');
                    break;
                case 'n':
                    sb.Append('\n');
                    break;
                case 'r':
                    sb.Append('\r');
                    break;
                case 'v':
                    sb.Append('\v');
                    break;
                case 'a':
                    sb.Append('\u0007');
                    break;
                case >= '0' and <= '7':
                {
                    int v = e - '0';
                    int n = 1;
                    while (n < 3 && i < b.Length && b[i] >= (byte)'0' && b[i] <= (byte)'7')
                    {
                        v = (v * 8) + (b[i] - (byte)'0');
                        i++;
                        n++;
                    }
                    sb.Append((char)v);
                    break;
                }
                case 'x':
                    AppendCodePoint(sb, ReadHex(b, ref i, 2, "truncated \\xXX escape"));
                    break;
                case 'u':
                    AppendCodePoint(sb, ReadHex(b, ref i, 4, "truncated \\uXXXX escape"));
                    break;
                case 'U':
                    AppendCodePoint(sb, ReadHex(b, ref i, 8, "truncated \\UXXXXXXXX escape"));
                    break;
                case 'N':
                    throw new EmulatorError("'unicodeescape' codec: \\N{...} escapes are not supported");
                default:
                    sb.Append('\\').Append(e);
                    break;
            }
        }
        return sb.ToString();
    }

    private static long ReadHex(byte[] b, ref int i, int digits, string error)
    {
        long v = 0;
        for (int k = 0; k < digits; k++)
        {
            if (i >= b.Length)
            {
                throw new EmulatorError("'unicodeescape' codec can't decode bytes: " + error);
            }
            int d = HexValue(b[i]);
            if (d < 0)
            {
                throw new EmulatorError("'unicodeescape' codec can't decode bytes: " + error);
            }
            v = (v * 16) + d;
            i++;
        }
        return v;
    }

    private static int HexValue(byte c)
    {
        if (c >= (byte)'0' && c <= (byte)'9')
        {
            return c - (byte)'0';
        }
        if (c >= (byte)'a' && c <= (byte)'f')
        {
            return c - (byte)'a' + 10;
        }
        if (c >= (byte)'A' && c <= (byte)'F')
        {
            return c - (byte)'A' + 10;
        }
        return -1;
    }

    private static void AppendCodePoint(StringBuilder sb, long cp)
    {
        if (cp > 0x10FFFF)
        {
            throw new EmulatorError("'unicodeescape' codec can't decode bytes: illegal Unicode character");
        }
        if (cp < 0x10000)
        {
            sb.Append((char)cp);
        }
        else
        {
            sb.Append(char.ConvertFromUtf32((int)cp));
        }
    }

    private sealed class Flow
    {
        private readonly string _s;
        private int _i;

        public Flow(string s)
        {
            _s = s;
        }

        private char At(int i)
        {
            if (i < 0 || i >= _s.Length)
            {
                throw new InvalidOperationException("IndexError: string index out of range");
            }
            return _s[i];
        }

        private void Ws()
        {
            while (_i < _s.Length && " \t\r\n".IndexOf(_s[_i]) >= 0)
            {
                _i++;
            }
        }

        public object? Value()
        {
            Ws();
            int ch = _i < _s.Length ? _s[_i] : -1;
            if (ch == '{')
            {
                return Mapping();
            }
            if (ch == '[')
            {
                return Seq();
            }
            if (ch == '"' || ch == '\'')
            {
                char q = (char)ch;
                int j = _i + 1;
                while (j < _s.Length)
                {
                    if (_s[j] == q && (q == '\'' || _s[j - 1] != '\\'))
                    {
                        break;
                    }
                    j++;
                }
                int end = Math.Min(j + 1, _s.Length);
                string quoted = _s.Substring(_i, end - _i);
                _i = j + 1;
                return Scalar(quoted);
            }
            int k = _i;
            while (k < _s.Length && ",]}".IndexOf(_s[k]) < 0)
            {
                if (_s[k] == ':' && (k + 1 >= _s.Length || " ,]}".IndexOf(_s[k + 1]) >= 0))
                {
                    break;
                }
                k++;
            }
            string tok = _i <= _s.Length ? _s.Substring(_i, k - _i) : string.Empty;
            _i = Math.Max(_i, k);
            return Scalar(tok);
        }

        private PyDict Mapping()
        {
            _i++;
            var o = new PyDict();
            while (true)
            {
                int before = _i;
                Ws();
                if (At(_i) == '}')
                {
                    _i++;
                    return o;
                }
                object? k = Value();
                Ws();
                if (At(_i) != ':')
                {
                    throw new EmulatorError("expected ':' in flow map: " + _s);
                }
                _i++;
                object? v = Value();
                o[Py.Str(k)] = v;
                Ws();
                if (At(_i) == ',')
                {
                    _i++;
                }
                if (_i == before)
                {
                    throw new EmulatorError("cannot parse flow map: " + _s);
                }
            }
        }

        private List<object?> Seq()
        {
            _i++;
            var o = new List<object?>();
            while (true)
            {
                int before = _i;
                Ws();
                if (At(_i) == ']')
                {
                    _i++;
                    return o;
                }
                o.Add(Value());
                Ws();
                if (At(_i) == ',')
                {
                    _i++;
                }
                if (_i == before)
                {
                    throw new EmulatorError("cannot parse flow list: " + _s);
                }
            }
        }
    }

    private static object? ValueOf(string text)
    {
        string t = Py.Strip(text);
        if (t.StartsWith('{') || t.StartsWith('['))
        {
            return new Flow(t).Value();
        }
        return Scalar(t);
    }

    private static (string Key, string Rest)? SplitKey(string s)
    {
        bool inQuote = false;
        char q = '\0';
        for (int i = 0; i < s.Length; i++)
        {
            char ch = s[i];
            if (inQuote)
            {
                if (ch == q)
                {
                    inQuote = false;
                }
                continue;
            }
            if ((ch == '"' || ch == '\'') && i == 0)
            {
                inQuote = true;
                q = ch;
            }
            else if (ch == ':' && (i + 1 == s.Length || s[i + 1] == ' ' || s[i + 1] == '\t'))
            {
                return (Py.Str(Scalar(s.Substring(0, i))), Py.Strip(s.Substring(i + 1)));
            }
        }
        return null;
    }

    private static bool IsItem(string text) => text.StartsWith("- ", StringComparison.Ordinal) || text == "-";

    private sealed class BlockParser
    {
        private readonly List<(int Indent, string Text)> _lines;
        private int _pos;

        public BlockParser(List<(int Indent, string Text)> lines)
        {
            _lines = lines;
        }

        public object? Block(int indent)
        {
            if (_pos >= _lines.Count)
            {
                return null;
            }
            if (IsItem(_lines[_pos].Text))
            {
                var items = new List<object?>();
                while (_pos < _lines.Count && _lines[_pos].Indent == indent && IsItem(_lines[_pos].Text))
                {
                    string content = Py.Strip(_lines[_pos].Text.Substring(1));
                    int itemIndent = indent + 2;
                    if (content.Length == 0)
                    {
                        _pos++;
                        items.Add(_pos < _lines.Count && _lines[_pos].Indent > indent ? Block(_lines[_pos].Indent) : null);
                        continue;
                    }
                    bool flowOrQuoted = content.StartsWith('{') || content.StartsWith('[') || content.StartsWith('"') || content.StartsWith('\'');
                    (string Key, string Rest)? itemKv = flowOrQuoted ? null : SplitKey(content);
                    if (itemKv is null)
                    {
                        items.Add(ValueOf(content));
                        _pos++;
                        continue;
                    }
                    // mapping item: rewrite the first line as a key line at item indent
                    _lines[_pos] = (itemIndent, content);
                    items.Add(Block(itemIndent));
                }
                return items;
            }
            var map = new PyDict();
            while (_pos < _lines.Count && _lines[_pos].Indent == indent)
            {
                string content = _lines[_pos].Text;
                (string Key, string Rest) kv = SplitKey(content) ?? throw new EmulatorError("cannot parse line: " + content);
                _pos++;
                if (kv.Rest.Length > 0)
                {
                    map[kv.Key] = ValueOf(kv.Rest);
                }
                else if (_pos < _lines.Count && (_lines[_pos].Indent > indent ||
                         (_lines[_pos].Indent == indent && _lines[_pos].Text.StartsWith("- ", StringComparison.Ordinal))))
                {
                    map[kv.Key] = Block(_lines[_pos].Indent);
                }
                else
                {
                    map[kv.Key] = null;
                }
            }
            return map;
        }
    }

    public static object? Loads(string text)
    {
        var lines = new List<(int Indent, string Text)>();
        foreach (string raw in Py.SplitLines(text))
        {
            string trimmed = Py.Strip(raw);
            if (trimmed == "---" || trimmed == "...")
            {
                continue;
            }
            string ln = StripComment(raw);
            if (Py.Strip(ln).Length > 0)
            {
                lines.Add((ln.Length - ln.TrimStart(' ').Length, Py.Strip(ln)));
            }
        }
        return lines.Count > 0 ? new BlockParser(lines).Block(lines[0].Indent) : null;
    }
}
