using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;

namespace Umbra.Emulator;

/// <summary>CSV (<c>prompt[,expected][,category][,system]</c>) or OpenAI chat-log JSONL to UMBRA dataset JSONL
/// (port of <c>convert.py</c>).</summary>
public static class DatasetConverter
{
    private static readonly string[] Columns = { "prompt", "expected", "category", "system" };
    private static readonly string[] ExtraKeys = { "tools", "response_format", "max_tokens", "context", "tags" };

    private static PyDict MakeCase(int idx, List<object?> messages, object? expected, object? category, PyDict? extra = null)
    {
        var c = new PyDict
        {
            { "id", "case-" + idx.ToString("D4", CultureInfo.InvariantCulture) },
            { "category", Py.Or(category, "general") },
            { "difficulty", "medium" },
            { "messages", messages },
        };
        if (Py.Truthy(expected))
        {
            c["expected"] = new PyDict { { "type", "text" }, { "answer", expected } };
        }
        if (extra is not null)
        {
            foreach (KeyValuePair<string, object?> kv in extra)
            {
                if (kv.Value is not null)
                {
                    c[kv.Key] = kv.Value;
                }
            }
        }
        return c;
    }

    public static List<PyDict> FromCsv(string text)
    {
        List<List<string>> rows = PyCsv.Read(text.TrimStart('\uFEFF'));
        var result = new List<PyDict>();
        if (rows.Count == 0)
        {
            return result;
        }
        List<string> head = rows[0].Select(h => Py.AsciiLower(Py.Strip(h))).ToList();
        var idx = new Dictionary<string, int>(StringComparer.Ordinal);
        List<List<string>> body;
        if (head.Contains("prompt"))
        {
            foreach (string col in Columns)
            {
                int i = head.IndexOf(col);
                if (i >= 0)
                {
                    idx[col] = i;
                }
            }
            body = rows.Skip(1).ToList();
        }
        else
        {
            for (int i = 0; i < Columns.Length; i++)
            {
                idx[Columns[i]] = i;
            }
            body = rows;
        }
        foreach (List<string> r in body)
        {
            string? Col(string name)
            {
                if (!idx.TryGetValue(name, out int i) || i >= r.Count)
                {
                    return null;
                }
                string v = Py.Strip(r[i]);
                return v.Length > 0 ? v : null;
            }

            string? prompt = Col("prompt");
            if (prompt is null)
            {
                continue;
            }
            var msgs = new List<object?>();
            string? system = Col("system");
            if (system is not null)
            {
                msgs.Add(new PyDict { { "role", "system" }, { "content", system } });
            }
            msgs.Add(new PyDict { { "role", "user" }, { "content", prompt } });
            result.Add(MakeCase(result.Count + 1, msgs, Col("expected"), Col("category")));
        }
        return result;
    }

    public static List<PyDict> FromJsonl(string text)
    {
        var result = new List<PyDict>();
        foreach (string raw in Py.SplitLines(text.TrimStart('\uFEFF')))
        {
            string line = Py.Strip(raw);
            if (line.Length == 0)
            {
                continue;
            }
            PyDict o = Py.AsDict(PyJson.Loads(line));
            List<object?> msgs = Py.Iter(o.Get("messages"));
            if (msgs.Count == 0)
            {
                continue;
            }
            object? expected = o.Get("expected");
            object? expText;
            if (expected is PyDict)
            {
                expText = null;
            }
            else
            {
                expText = expected;
                expected = null;
            }
            if (Py.Equal(Py.AsDict(msgs[msgs.Count - 1]).Get("role"), "assistant"))
            {
                PyDict last = Py.AsDict(msgs[msgs.Count - 1]);
                msgs.RemoveAt(msgs.Count - 1);
                if (expText is null && expected is null && last.Get("content") is string lastContent)
                {
                    expText = lastContent;
                }
            }
            var extra = new PyDict();
            foreach (string k in ExtraKeys)
            {
                extra[k] = o.Get(k);
            }
            PyDict c = MakeCase(result.Count + 1, msgs, expText, o.Get("category"), extra);
            if (expected is PyDict expectedDict)
            {
                c["expected"] = expectedDict;
            }
            if (Py.Truthy(o.Get("id")))
            {
                c["id"] = Py.Str(o.Get("id"));
            }
            result.Add(c);
        }
        return result;
    }

    /// <summary>Python <c>Path.suffix</c> of the final path component.</summary>
    public static string Suffix(string path)
    {
        string name = path;
        int slash = Math.Max(name.LastIndexOf('/'), OperatingSystem.IsWindows() ? name.LastIndexOf('\\') : -1);
        if (slash >= 0)
        {
            name = name.Substring(slash + 1);
        }
        int i = name.LastIndexOf('.');
        return i > 0 && i < name.Length - 1 ? name.Substring(i) : string.Empty;
    }

    public static int Convert(string src, string dst)
    {
        string text = Py.ReadText(src);
        List<PyDict> cases = Py.AsciiLower(Suffix(Py.PathStr(src))) == ".csv" ? FromCsv(text) : FromJsonl(text);
        Py.EnsureParentDirectory(dst);
        var sb = new StringBuilder();
        foreach (PyDict c in cases)
        {
            sb.Append(PyJson.Dumps(c, ensureAscii: false)).Append('\n');
        }
        File.WriteAllBytes(dst, Py.StrictUtf8.GetBytes(sb.ToString()));
        return cases.Count;
    }
}
