using System.Globalization;
using System.Text.Json;

namespace Umbra.Evaluator;

/// <summary>
/// Strict RFC 8259 parsing into the evaluator value model (JsonMap / List&lt;object?&gt; / string / long / double /
/// bool / null), preserving object key order; duplicate keys: last value wins at the first position (Python).
/// </summary>
public static class JsonIO
{
    private static readonly JsonDocumentOptions Options = new()
    {
        AllowTrailingCommas = false,
        CommentHandling = JsonCommentHandling.Disallow,
        MaxDepth = 1000,
    };

    /// <summary>Python <c>json.loads</c>; throws <see cref="UmbraException"/> (ValueError) on invalid input.</summary>
    public static object? Parse(string text)
    {
        if (TryParse(text, out object? value, out string? error))
        {
            return value;
        }
        throw new UmbraException("invalid JSON: " + error);
    }

    public static bool TryParse(string text, out object? value) => TryParse(text, out value, out _);

    public static bool TryParse(string text, out object? value, out string? error)
    {
        try
        {
            using var doc = JsonDocument.Parse(text, Options);
            value = Convert(doc.RootElement);
            error = null;
            return true;
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or ArgumentException or FormatException)
        {
            value = null;
            error = e.Message;
            return false;
        }
    }

    private static object? Convert(JsonElement e)
    {
        switch (e.ValueKind)
        {
            case JsonValueKind.Object:
            {
                var map = new JsonMap();
                foreach (JsonProperty p in e.EnumerateObject())
                {
                    map[p.Name] = Convert(p.Value);
                }
                return map;
            }
            case JsonValueKind.Array:
            {
                var list = new List<object?>();
                foreach (JsonElement item in e.EnumerateArray())
                {
                    list.Add(Convert(item));
                }
                return list;
            }
            case JsonValueKind.String:
                return e.GetString();
            case JsonValueKind.Number:
            {
                string raw = e.GetRawText();
                if (raw.IndexOfAny(new[] { '.', 'e', 'E' }) < 0 &&
                    long.TryParse(raw, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out long l))
                {
                    return l;
                }
                return double.Parse(raw, NumberStyles.Float, CultureInfo.InvariantCulture);
            }
            case JsonValueKind.True:
                return true;
            case JsonValueKind.False:
                return false;
            default:
                return null;
        }
    }
}
