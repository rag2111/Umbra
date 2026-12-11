using System.Text.RegularExpressions;

namespace Umbra.Evaluator;

/// <summary>
/// Small, dependency-free JSON Schema validator (draft 2020-12 subset, SPEC §4.5, Python <c>jsonschema_lite.py</c>).
/// </summary>
public sealed class JsonSchemaLite
{
    private readonly object? _root;

    public JsonSchemaLite(object? root)
    {
        _root = root;
    }

    public static List<string> Validate(object? instance, object? schema) => new JsonSchemaLite(schema).Errors(instance);

    private static bool IsType(object? value, object? t)
    {
        if (t is not string ts)
        {
            return true;
        }
        switch (ts)
        {
            case "null":
                return value is null;
            case "boolean":
                return value is bool;
            case "integer":
                if (value is bool)
                {
                    return false;
                }
                return Py.IsInteger(value) || (value is double d && !double.IsInfinity(d) && !double.IsNaN(d) && Math.Floor(d) == d);
            case "number":
                return Py.IsNumber(value);
            case "string":
                return value is string;
            case "array":
                return value is List<object?>;
            case "object":
                return value is JsonMap;
            default:
                return true;
        }
    }

    private static bool Eq(object? a, object? b)
    {
        if (a is bool || b is bool)
        {
            return a is bool x && b is bool y && x == y;
        }
        if (Py.IsNumber(a) && Py.IsNumber(b))
        {
            return Py.ToDouble(a) == Py.ToDouble(b);
        }
        return PyEquals(a, b);
    }

    /// <summary>Python <c>==</c> on the JSON value model (bool compares equal to 0/1 like Python).</summary>
    internal static bool PyEquals(object? a, object? b)
    {
        if (a is null || b is null)
        {
            return a is null && b is null;
        }
        bool an = Py.IsNumber(a) || a is bool;
        bool bn = Py.IsNumber(b) || b is bool;
        if (an && bn)
        {
            return Py.ToDouble(a) == Py.ToDouble(b);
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
                if (!PyEquals(la[i], lb[i]))
                {
                    return false;
                }
            }
            return true;
        }
        if (a is JsonMap ma && b is JsonMap mb)
        {
            if (ma.Count != mb.Count)
            {
                return false;
            }
            foreach (var kv in ma)
            {
                if (!mb.TryGetValue(kv.Key, out object? other) || !PyEquals(kv.Value, other))
                {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    private object? ResolveRef(object? reference)
    {
        if (reference is not string r || !r.StartsWith('#'))
        {
            throw new UmbraException($"only local $ref supported: {Py.Str(reference)}");
        }
        object? node = _root;
        foreach (string part in r.Substring(1).Split('/').Where(p => p.Length > 0))
        {
            string key = part.Replace("~1", "/").Replace("~0", "~");
            if (node is JsonMap m && m.TryGetValue(key, out object? next))
            {
                node = next;
            }
            else
            {
                throw new UmbraException($"unresolvable $ref: {r}");
            }
        }
        return node;
    }

    public List<string> Errors(object? instance) => Errors(instance, _root, "$");

    public List<string> Errors(object? instance, object? schema, string path)
    {
        var output = new List<string>();
        Check(instance, schema ?? _root, path, output);
        return output;
    }

    private static bool Has(JsonMap s, string key) => s.ContainsKey(key);

    private static double Num(object? v) => Py.ToDouble(v);

    private void Check(object? v, object? schema, string path, List<string> output)
    {
        if (schema is true || (schema is JsonMap empty && empty.Count == 0))
        {
            return;
        }
        if (schema is false)
        {
            output.Add($"{path}: not allowed");
            return;
        }
        if (schema is not JsonMap s)
        {
            return;
        }
        if (Has(s, "$ref"))
        {
            Check(v, ResolveRef(s["$ref"]), path, output);
        }
        object? t = s.Get("type");
        if (t is not null)
        {
            List<object?> types = t as List<object?> ?? new List<object?> { t };
            if (!types.Any(x => IsType(v, x)))
            {
                output.Add($"{path}: expected type {string.Join("|", types.Select(Py.Str))}");
                return;
            }
        }
        if (Has(s, "enum") && !(s["enum"] as List<object?> ?? new List<object?>()).Any(e => Eq(v, e)))
        {
            output.Add($"{path}: value not in enum");
        }
        if (Has(s, "const") && !Eq(v, s["const"]))
        {
            output.Add($"{path}: value differs from const");
        }
        if (Py.IsNumber(v))
        {
            double x = Py.ToDouble(v);
            if (Has(s, "minimum") && x < Num(s["minimum"]))
            {
                output.Add($"{path}: below minimum {Py.Str(s["minimum"])}");
            }
            if (Has(s, "maximum") && x > Num(s["maximum"]))
            {
                output.Add($"{path}: above maximum {Py.Str(s["maximum"])}");
            }
            if (Has(s, "exclusiveMinimum") && x <= Num(s["exclusiveMinimum"]))
            {
                output.Add($"{path}: not above exclusiveMinimum");
            }
            if (Has(s, "exclusiveMaximum") && x >= Num(s["exclusiveMaximum"]))
            {
                output.Add($"{path}: not below exclusiveMaximum");
            }
        }
        if (v is string str)
        {
            if (Has(s, "minLength") && Py.Len(str) < Num(s["minLength"]))
            {
                output.Add($"{path}: shorter than minLength");
            }
            if (Has(s, "maxLength") && Py.Len(str) > Num(s["maxLength"]))
            {
                output.Add($"{path}: longer than maxLength");
            }
            if (Has(s, "pattern") && !Regex.IsMatch(str, Py.Str(s["pattern"]), RegexOptions.CultureInvariant))
            {
                output.Add($"{path}: does not match pattern");
            }
        }
        if (v is JsonMap obj)
        {
            foreach (object? req in s.Get("required") as List<object?> ?? new List<object?>())
            {
                if (!(req is string rs && obj.ContainsKey(rs)))
                {
                    output.Add($"{path}: missing required property '{Py.Str(req)}'");
                }
            }
            JsonMap props = s.Get("properties") as JsonMap ?? new JsonMap();
            foreach (var kv in props)
            {
                if (obj.TryGetValue(kv.Key, out object? pv))
                {
                    Check(pv, kv.Value, $"{path}.{kv.Key}", output);
                }
            }
            object? ap = Py.GetOr(s, "additionalProperties", true);
            if (ap is not true)
            {
                var names = obj.Keys.ToList();
                names.Sort(CodePointComparer.Instance);
                foreach (string name in names)
                {
                    if (props.ContainsKey(name))
                    {
                        continue;
                    }
                    if (ap is false)
                    {
                        output.Add($"{path}: additional property '{name}' not allowed");
                    }
                    else
                    {
                        Check(obj[name], ap, $"{path}.{name}", output);
                    }
                }
            }
        }
        if (v is List<object?> arr)
        {
            if (Has(s, "minItems") && arr.Count < Num(s["minItems"]))
            {
                output.Add($"{path}: fewer than minItems");
            }
            if (Has(s, "maxItems") && arr.Count > Num(s["maxItems"]))
            {
                output.Add($"{path}: more than maxItems");
            }
            if (Has(s, "items") && s["items"] is JsonMap or bool)
            {
                for (int i = 0; i < arr.Count; i++)
                {
                    Check(arr[i], s["items"], $"{path}[{i}]", output);
                }
            }
        }
        foreach (object? sub in s.Get("allOf") as List<object?> ?? new List<object?>())
        {
            Check(v, sub, path, output);
        }
        if (Has(s, "anyOf"))
        {
            var subs = s["anyOf"] as List<object?> ?? new List<object?>();
            if (!subs.Any(sub => Errors(v, sub, path).Count == 0))
            {
                output.Add($"{path}: matches none of anyOf");
            }
        }
        if (Has(s, "oneOf"))
        {
            var subs = s["oneOf"] as List<object?> ?? new List<object?>();
            int n = subs.Count(sub => Errors(v, sub, path).Count == 0);
            if (n != 1)
            {
                output.Add($"{path}: matches {n} of oneOf (expected exactly 1)");
            }
        }
    }
}
