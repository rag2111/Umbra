using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Umbra.Evaluator;

/// <summary>
/// Minimal YAML 1.1 reader producing the same values as PyYAML <c>safe_load</c> for the subset used by UMBRA
/// configuration and rubric files: block mappings and sequences (incl. compact "- key: value" items), flow
/// mappings / sequences, plain / single-quoted / double-quoted scalars, literal (<c>|</c>) and folded (<c>&gt;</c>)
/// block scalars with chomping indicators, comments and document markers. Implicit typing follows PyYAML
/// (null/~, yes/no/on/off/true/false, ints incl. 0x/0o/0b/legacy octal, floats that contain a dot, .inf/.nan).
/// Dates/timestamps stay strings (their <c>str()</c> form is identical for plain dates). Anchors, aliases, tags
/// and complex keys are not supported.
/// </summary>
public sealed class MiniYaml
{
    private readonly string[] _lines;
    private int _pos;

    private static readonly Regex IntDec = new("^[-+]?(?:0|[1-9][0-9_]*)$", RegexOptions.CultureInvariant);
    private static readonly Regex IntOct = new("^[-+]?0[0-7_]+$", RegexOptions.CultureInvariant);
    private static readonly Regex IntOct2 = new("^[-+]?0o[0-7_]+$", RegexOptions.CultureInvariant);
    private static readonly Regex IntHex = new("^[-+]?0x[0-9a-fA-F_]+$", RegexOptions.CultureInvariant);
    private static readonly Regex IntBin = new("^[-+]?0b[0-1_]+$", RegexOptions.CultureInvariant);
    private static readonly Regex FloatRe = new(
        @"^(?:[-+]?(?:[0-9][0-9_]*)\.[0-9_]*(?:[eE][-+][0-9]+)?|\.[0-9][0-9_]*(?:[eE][-+][0-9]+)?)$",
        RegexOptions.CultureInvariant);

    private MiniYaml(string text)
    {
        text = text.TrimStart('\uFEFF').Replace("\r\n", "\n").Replace('\r', '\n');
        _lines = text.Split('\n');
    }

    /// <summary>Parse one YAML document (null for an empty document).</summary>
    public static object? Parse(string text) => new MiniYaml(text).ParseDocument();

    public static object? Load(string path) => Parse(Py.ReadText(path));

    private UmbraException Error(string message) =>
        new($"YAML error at line {Math.Min(_pos, _lines.Length - 1) + 1}: {message}");

    // ------------------------------------------------------------------ line helpers
    private static int IndentOf(string line)
    {
        int i = 0;
        while (i < line.Length && line[i] == ' ')
        {
            i++;
        }
        return i;
    }

    private static bool IsBlankOrComment(string line)
    {
        string t = line.TrimStart(' ', '\t');
        return t.Length == 0 || t[0] == '#';
    }

    private static bool IsDocMarker(string line) =>
        (line.StartsWith("---", StringComparison.Ordinal) && line.Substring(3).Trim(' ', '\t').Length == 0) ||
        (line.StartsWith("...", StringComparison.Ordinal) && line.Substring(3).Trim(' ', '\t').Length == 0) ||
        line.StartsWith('%');

    private void SkipBlank()
    {
        while (_pos < _lines.Length && (IsBlankOrComment(_lines[_pos]) || IsDocMarker(_lines[_pos])))
        {
            _pos++;
        }
    }

    private static bool IsSeqItem(string content) =>
        content == "-" || content.StartsWith("- ", StringComparison.Ordinal) || content.StartsWith("-\t", StringComparison.Ordinal);

    /// <summary>Index of the ':' that ends a block mapping key in <paramref name="content"/>, or -1.</summary>
    private static int FindMapColon(string content)
    {
        if (content.Length == 0)
        {
            return -1;
        }
        char first = content[0];
        if (first is '{' or '[' or '#' or '|' or '>')
        {
            return -1;
        }
        int i = 0;
        if (first is '"' or '\'')
        {
            int end = QuotedEnd(content, 0);
            if (end < 0)
            {
                return -1;
            }
            i = end + 1;
            while (i < content.Length && (content[i] == ' ' || content[i] == '\t'))
            {
                i++;
            }
            if (i < content.Length && content[i] == ':' && (i + 1 == content.Length || content[i + 1] is ' ' or '\t'))
            {
                return i;
            }
            return -1;
        }
        for (; i < content.Length; i++)
        {
            char c = content[i];
            if (c == '#' && i > 0 && content[i - 1] is ' ' or '\t')
            {
                return -1;
            }
            if (c == ':' && (i + 1 == content.Length || content[i + 1] is ' ' or '\t'))
            {
                return i;
            }
        }
        return -1;
    }

    /// <summary>Index of the closing quote of the quoted scalar starting at <paramref name="start"/>, or -1.</summary>
    private static int QuotedEnd(string s, int start)
    {
        char q = s[start];
        int i = start + 1;
        while (i < s.Length)
        {
            char c = s[i];
            if (q == '"' && c == '\\')
            {
                i += 2;
                continue;
            }
            if (c == q)
            {
                if (q == '\'' && i + 1 < s.Length && s[i + 1] == '\'')
                {
                    i += 2;
                    continue;
                }
                return i;
            }
            i++;
        }
        return -1;
    }

    /// <summary>Remove a trailing comment (a '#' preceded by whitespace, outside quoted scalars).</summary>
    private static string StripComment(string s)
    {
        int i = 0;
        char prevNonSpace = '\0';
        while (i < s.Length)
        {
            char c = s[i];
            if ((c == '"' || c == '\'') && (prevNonSpace == '\0' || ":,[{-?".IndexOf(prevNonSpace) >= 0))
            {
                int end = QuotedEnd(s, i);
                if (end < 0)
                {
                    return s;
                }
                i = end + 1;
                prevNonSpace = c;
                continue;
            }
            if (c == '#' && (i == 0 || s[i - 1] is ' ' or '\t'))
            {
                return s.Substring(0, i);
            }
            if (c != ' ' && c != '\t')
            {
                prevNonSpace = c;
            }
            i++;
        }
        return s;
    }

    // ------------------------------------------------------------------ block structure
    private object? ParseDocument()
    {
        SkipBlank();
        if (_pos >= _lines.Length)
        {
            return null;
        }
        int indent = IndentOf(_lines[_pos]);
        object? node = ParseBlockNode(indent, indent - 1);
        SkipBlank();
        if (_pos < _lines.Length)
        {
            throw Error("unexpected content");
        }
        return node;
    }

    private object? ParseBlockNode(int indent, int parentIndent)
    {
        string content = _lines[_pos].Substring(indent);
        if (IsSeqItem(content))
        {
            return ParseSequence(indent);
        }
        if (FindMapColon(content) >= 0)
        {
            return ParseMapping(indent);
        }
        _pos++;
        return ParseInlineValue(content, parentIndent, allowSameIndentSeq: false);
    }

    private JsonMap ParseMapping(int indent)
    {
        var map = new JsonMap();
        while (true)
        {
            SkipBlank();
            if (_pos >= _lines.Length)
            {
                break;
            }
            string line = _lines[_pos];
            int ind = IndentOf(line);
            if (ind < indent)
            {
                break;
            }
            if (ind > indent)
            {
                throw Error("bad indentation of a mapping entry");
            }
            string content = line.Substring(ind);
            if (IsSeqItem(content))
            {
                break;
            }
            int colon = FindMapColon(content);
            if (colon < 0)
            {
                throw Error("expected 'key: value'");
            }
            string key = ParseKey(content.Substring(0, colon));
            string rest = content.Substring(colon + 1);
            _pos++;
            map[key] = ParseInlineValue(rest, indent, allowSameIndentSeq: true);
        }
        return map;
    }

    private List<object?> ParseSequence(int indent)
    {
        var list = new List<object?>();
        while (true)
        {
            SkipBlank();
            if (_pos >= _lines.Length)
            {
                break;
            }
            string line = _lines[_pos];
            int ind = IndentOf(line);
            if (ind < indent)
            {
                break;
            }
            if (ind > indent)
            {
                throw Error("bad indentation of a sequence entry");
            }
            string content = line.Substring(ind);
            if (!IsSeqItem(content))
            {
                break;
            }
            string after = content.Length > 1 ? content.Substring(2) : "";
            int sp = 0;
            while (sp < after.Length && (after[sp] == ' ' || after[sp] == '\t'))
            {
                sp++;
            }
            string rest = after.Substring(sp);
            if (rest.Length == 0 || rest[0] == '#')
            {
                _pos++;
                list.Add(ParseInlineValue("", indent, allowSameIndentSeq: false));
                continue;
            }
            int childIndent = indent + 2 + sp;
            if (IsSeqItem(rest) || FindMapColon(rest) >= 0)
            {
                _lines[_pos] = new string(' ', childIndent) + rest;
                list.Add(ParseBlockNode(childIndent, indent));
                continue;
            }
            _pos++;
            list.Add(ParseInlineValue(rest, indent, allowSameIndentSeq: false));
        }
        return list;
    }

    private string ParseKey(string raw)
    {
        string k = raw.Trim(' ', '\t');
        if (k.Length > 0 && (k[0] == '"' || k[0] == '\''))
        {
            int pos = 0;
            return ParseQuoted(k, ref pos);
        }
        return k;
    }

    /// <summary>Value text after "key:" or "- " (<paramref name="parentIndent"/> = indent of the owning node).</summary>
    private object? ParseInlineValue(string rest, int parentIndent, bool allowSameIndentSeq)
    {
        string v = StripComment(rest).Trim(' ', '\t');
        if (v.Length == 0)
        {
            SkipBlank();
            if (_pos < _lines.Length)
            {
                int ind = IndentOf(_lines[_pos]);
                string content = _lines[_pos].Substring(ind);
                if (ind > parentIndent)
                {
                    return ParseBlockNode(ind, parentIndent);
                }
                if (allowSameIndentSeq && ind == parentIndent && IsSeqItem(content))
                {
                    return ParseSequence(ind);
                }
            }
            return null;
        }
        char c = v[0];
        if (c == '|' || c == '>')
        {
            return ParseBlockScalar(v, parentIndent);
        }
        if (c == '[' || c == '{')
        {
            return ParseFlowText(v, parentIndent);
        }
        if (c == '"' || c == '\'')
        {
            int pos = 0;
            string s = ParseQuoted(v, ref pos);
            if (v.Substring(pos).Trim(' ', '\t').Length != 0)
            {
                throw Error("unexpected text after a quoted scalar");
            }
            return s;
        }
        if (c is '&' or '*' or '!')
        {
            throw Error("anchors, aliases and tags are not supported");
        }
        var sb = new StringBuilder(v);
        while (_pos < _lines.Length)
        {
            int look = _pos;
            int blanks = 0;
            while (look < _lines.Length && _lines[look].Trim(' ', '\t').Length == 0)
            {
                blanks++;
                look++;
            }
            if (look >= _lines.Length)
            {
                break;
            }
            string next = _lines[look];
            int ind = IndentOf(next);
            string body = next.Substring(ind).TrimStart('\t');
            if (ind <= parentIndent || body.StartsWith('#'))
            {
                break;
            }
            string piece = StripComment(body).Trim(' ', '\t');
            sb.Append(blanks > 0 ? new string('\n', blanks) : " ").Append(piece);
            _pos = look + 1;
            if (piece.Length != body.Trim(' ', '\t').Length)
            {
                break;
            }
        }
        return Resolve(sb.ToString());
    }

    private string ParseBlockScalar(string header, int parentIndent)
    {
        bool folded = header[0] == '>';
        char chomp = 'c';
        int explicitIndent = 0;
        for (int i = 1; i < header.Length; i++)
        {
            char h = header[i];
            if (h == '-' || h == '+')
            {
                chomp = h;
            }
            else if (h >= '1' && h <= '9')
            {
                explicitIndent = h - '0';
            }
            else if (h == ' ' || h == '\t' || h == '#')
            {
                break;
            }
            else
            {
                throw Error("invalid block scalar header");
            }
        }
        int baseIndent = Math.Max(parentIndent, 0);
        int contentIndent = explicitIndent > 0 ? baseIndent + explicitIndent : -1;
        var lines = new List<string>();
        var pending = new List<string>();
        while (_pos < _lines.Length)
        {
            string line = _lines[_pos];
            if (line.Trim(' ').Length == 0)
            {
                pending.Add(line);
                _pos++;
                continue;
            }
            int ind = IndentOf(line);
            if (contentIndent < 0)
            {
                if (ind <= parentIndent)
                {
                    break;
                }
                contentIndent = ind;
            }
            if (ind < contentIndent)
            {
                break;
            }
            foreach (string blank in pending)
            {
                lines.Add(blank.Length > contentIndent ? blank.Substring(contentIndent) : "");
            }
            pending.Clear();
            lines.Add(line.Substring(contentIndent));
            _pos++;
        }
        // Blank lines after the scalar were consumed but only count as trailing line breaks ("keep" chomping).
        int trailing = pending.Count;
        string body;
        if (!folded)
        {
            body = string.Join("\n", lines);
        }
        else
        {
            var sb = new StringBuilder();
            for (int i = 0; i < lines.Count; i++)
            {
                string cur = lines[i];
                if (i > 0)
                {
                    string prev = lines[i - 1];
                    bool prevMore = prev.Length > 0 && (prev[0] == ' ' || prev[0] == '\t');
                    bool curMore = cur.Length > 0 && (cur[0] == ' ' || cur[0] == '\t');
                    if (prev.Length == 0 || prevMore || curMore)
                    {
                        sb.Append('\n');
                    }
                    else if (cur.Length > 0)
                    {
                        sb.Append(' ');
                    }
                }
                sb.Append(cur);
            }
            body = sb.ToString();
        }
        if (lines.Count == 0)
        {
            return chomp == '+' ? new string('\n', trailing) : "";
        }
        return chomp switch
        {
            '-' => body,
            '+' => body + "\n" + new string('\n', trailing),
            _ => body + "\n",
        };
    }

    // ------------------------------------------------------------------ flow collections
    private object? ParseFlowText(string first, int parentIndent)
    {
        var text = new StringBuilder(first);
        while (!FlowBalanced(text.ToString()))
        {
            if (_pos >= _lines.Length)
            {
                throw Error("unterminated flow collection");
            }
            string next = _lines[_pos];
            if (IndentOf(next) <= parentIndent && next.Trim(' ', '\t').Length > 0)
            {
                throw Error("unterminated flow collection");
            }
            text.Append(' ').Append(StripComment(next).Trim(' ', '\t'));
            _pos++;
        }
        string s = text.ToString();
        int pos = 0;
        object? value = ParseFlowNode(s, ref pos);
        SkipSpaces(s, ref pos);
        if (pos != s.Length)
        {
            throw Error("unexpected text after a flow collection");
        }
        return value;
    }

    private static bool FlowBalanced(string s)
    {
        int depth = 0;
        int i = 0;
        while (i < s.Length)
        {
            char c = s[i];
            if (c == '"' || c == '\'')
            {
                int end = QuotedEnd(s, i);
                if (end < 0)
                {
                    return false;
                }
                i = end + 1;
                continue;
            }
            if (c is '[' or '{')
            {
                depth++;
            }
            else if (c is ']' or '}')
            {
                depth--;
            }
            i++;
        }
        return depth <= 0;
    }

    private static void SkipSpaces(string s, ref int pos)
    {
        while (pos < s.Length && (s[pos] == ' ' || s[pos] == '\t'))
        {
            pos++;
        }
    }

    private object? ParseFlowNode(string s, ref int pos)
    {
        SkipSpaces(s, ref pos);
        if (pos >= s.Length)
        {
            return null;
        }
        char c = s[pos];
        if (c == '{')
        {
            return ParseFlowMap(s, ref pos);
        }
        if (c == '[')
        {
            return ParseFlowSeq(s, ref pos);
        }
        if (c == '"' || c == '\'')
        {
            return ParseQuoted(s, ref pos);
        }
        int start = pos;
        while (pos < s.Length && s[pos] != ',' && s[pos] != ']' && s[pos] != '}')
        {
            pos++;
        }
        return Resolve(s.Substring(start, pos - start).Trim(' ', '\t'));
    }

    private JsonMap ParseFlowMap(string s, ref int pos)
    {
        var map = new JsonMap();
        pos++;
        while (true)
        {
            SkipSpaces(s, ref pos);
            if (pos >= s.Length)
            {
                throw Error("unterminated flow mapping");
            }
            if (s[pos] == '}')
            {
                pos++;
                return map;
            }
            string key;
            if (s[pos] == '"' || s[pos] == '\'')
            {
                key = ParseQuoted(s, ref pos);
            }
            else
            {
                int start = pos;
                while (pos < s.Length && s[pos] != ',' && s[pos] != '}' &&
                       !(s[pos] == ':' && (pos + 1 == s.Length || s[pos + 1] is ' ' or '\t' or ',' or '}' or ']')))
                {
                    pos++;
                }
                key = s.Substring(start, pos - start).Trim(' ', '\t');
            }
            SkipSpaces(s, ref pos);
            object? value = null;
            if (pos < s.Length && s[pos] == ':')
            {
                pos++;
                SkipSpaces(s, ref pos);
                if (pos < s.Length && s[pos] != ',' && s[pos] != '}')
                {
                    value = ParseFlowNode(s, ref pos);
                }
            }
            map[key] = value;
            SkipSpaces(s, ref pos);
            if (pos < s.Length && s[pos] == ',')
            {
                pos++;
                continue;
            }
            if (pos < s.Length && s[pos] == '}')
            {
                continue;
            }
            throw Error("expected ',' or '}' in a flow mapping");
        }
    }

    private List<object?> ParseFlowSeq(string s, ref int pos)
    {
        var list = new List<object?>();
        pos++;
        while (true)
        {
            SkipSpaces(s, ref pos);
            if (pos >= s.Length)
            {
                throw Error("unterminated flow sequence");
            }
            if (s[pos] == ']')
            {
                pos++;
                return list;
            }
            list.Add(ParseFlowNode(s, ref pos));
            SkipSpaces(s, ref pos);
            if (pos < s.Length && s[pos] == ',')
            {
                pos++;
                continue;
            }
            if (pos < s.Length && s[pos] == ']')
            {
                continue;
            }
            throw Error("expected ',' or ']' in a flow sequence");
        }
    }

    // ------------------------------------------------------------------ scalars
    private string ParseQuoted(string s, ref int pos)
    {
        char q = s[pos];
        int end = QuotedEnd(s, pos);
        if (end < 0)
        {
            throw Error("unterminated quoted scalar (multi-line quoted scalars are not supported)");
        }
        string inner = s.Substring(pos + 1, end - pos - 1);
        pos = end + 1;
        if (q == '\'')
        {
            return inner.Replace("''", "'");
        }
        var sb = new StringBuilder();
        for (int i = 0; i < inner.Length; i++)
        {
            char c = inner[i];
            if (c != '\\')
            {
                sb.Append(c);
                continue;
            }
            if (++i >= inner.Length)
            {
                throw Error("bad escape in a double-quoted scalar");
            }
            char e = inner[i];
            switch (e)
            {
                case '0': sb.Append('\0'); break;
                case 'a': sb.Append('\a'); break;
                case 'b': sb.Append('\b'); break;
                case 't': sb.Append('\t'); break;
                case '\t': sb.Append('\t'); break;
                case 'n': sb.Append('\n'); break;
                case 'v': sb.Append('\v'); break;
                case 'f': sb.Append('\f'); break;
                case 'r': sb.Append('\r'); break;
                case 'e': sb.Append('\u001B'); break;
                case ' ': sb.Append(' '); break;
                case '"': sb.Append('"'); break;
                case '/': sb.Append('/'); break;
                case '\\': sb.Append('\\'); break;
                case 'N': sb.Append('\u0085'); break;
                case '_': sb.Append('\u00A0'); break;
                case 'L': sb.Append('\u2028'); break;
                case 'P': sb.Append('\u2029'); break;
                case 'x':
                    sb.Append(HexChar(inner, ref i, 2));
                    break;
                case 'u':
                    sb.Append(HexChar(inner, ref i, 4));
                    break;
                case 'U':
                    sb.Append(HexChar(inner, ref i, 8));
                    break;
                default:
                    throw Error($"unknown escape '\\{e}' in a double-quoted scalar");
            }
        }
        return sb.ToString();
    }

    private string HexChar(string s, ref int i, int n)
    {
        if (i + n >= s.Length)
        {
            throw Error("truncated escape in a double-quoted scalar");
        }
        string hex = s.Substring(i + 1, n);
        i += n;
        int cp = int.Parse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture);
        return char.ConvertFromUtf32(cp);
    }

    /// <summary>PyYAML implicit resolvers for plain scalars.</summary>
    public static object? Resolve(string s)
    {
        switch (s)
        {
            case "":
            case "~":
            case "null":
            case "Null":
            case "NULL":
                return null;
            case "yes":
            case "Yes":
            case "YES":
            case "true":
            case "True":
            case "TRUE":
            case "on":
            case "On":
            case "ON":
                return true;
            case "no":
            case "No":
            case "NO":
            case "false":
            case "False":
            case "FALSE":
            case "off":
            case "Off":
            case "OFF":
                return false;
            case ".inf":
            case ".Inf":
            case ".INF":
            case "+.inf":
            case "+.Inf":
            case "+.INF":
                return double.PositiveInfinity;
            case "-.inf":
            case "-.Inf":
            case "-.INF":
                return double.NegativeInfinity;
            case ".nan":
            case ".NaN":
            case ".NAN":
                return double.NaN;
        }
        char c0 = s[0];
        if (!(char.IsAsciiDigit(c0) || c0 == '-' || c0 == '+' || c0 == '.'))
        {
            return s;
        }
        string t = s.Replace("_", "");
        bool neg = t.StartsWith('-');
        string unsigned = t.TrimStart('-', '+');
        if (IntBin.IsMatch(s))
        {
            return Signed(neg, Convert.ToInt64(unsigned.Substring(2), 2));
        }
        if (IntHex.IsMatch(s))
        {
            return Signed(neg, long.Parse(unsigned.Substring(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture));
        }
        if (IntOct2.IsMatch(s))
        {
            return Signed(neg, Convert.ToInt64(unsigned.Substring(2), 8));
        }
        if (IntOct.IsMatch(s))
        {
            return Signed(neg, Convert.ToInt64(unsigned, 8));
        }
        if (IntDec.IsMatch(s))
        {
            if (long.TryParse(t, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out long l))
            {
                return l;
            }
            return double.Parse(t, NumberStyles.Float, CultureInfo.InvariantCulture);
        }
        if (FloatRe.IsMatch(s))
        {
            return double.Parse(t, NumberStyles.Float, CultureInfo.InvariantCulture);
        }
        return s;
    }

    private static long Signed(bool neg, long v) => neg ? -v : v;
}
