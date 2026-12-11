using System.Collections;

namespace Umbra.Evaluator;

/// <summary>
/// Insertion-ordered string-keyed dictionary with Python <c>dict</c> semantics: assigning an existing key keeps
/// its position, new keys are appended.
/// </summary>
public class OrderedMap<TValue> : IDictionary<string, TValue>
{
    private readonly List<string> _keys = new();
    private readonly Dictionary<string, TValue> _map = new(StringComparer.Ordinal);

    public OrderedMap()
    {
    }

    public OrderedMap(IEnumerable<KeyValuePair<string, TValue>> items)
    {
        foreach (var kv in items)
        {
            this[kv.Key] = kv.Value;
        }
    }

    public TValue this[string key]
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

    public ICollection<string> Keys => _keys.ToList();

    public ICollection<TValue> Values => _keys.Select(k => _map[k]).ToList();

    public int Count => _keys.Count;

    public bool IsReadOnly => false;

    /// <summary>Python <c>d.get(key)</c>: the value or <c>default</c>.</summary>
    public TValue? Get(string key) => _map.TryGetValue(key, out var v) ? v : default;

    /// <summary>Python <c>d.get(key, fallback)</c>: <paramref name="fallback"/> only when the key is absent.</summary>
    public TValue GetOr(string key, TValue fallback) => _map.TryGetValue(key, out var v) ? v : fallback;

    public void Add(string key, TValue value)
    {
        if (_map.ContainsKey(key))
        {
            throw new ArgumentException($"duplicate key '{key}'", nameof(key));
        }
        _keys.Add(key);
        _map[key] = value;
    }

    public void Add(KeyValuePair<string, TValue> item) => Add(item.Key, item.Value);

    public void Clear()
    {
        _keys.Clear();
        _map.Clear();
    }

    public bool Contains(KeyValuePair<string, TValue> item) =>
        _map.TryGetValue(item.Key, out var v) && EqualityComparer<TValue>.Default.Equals(v, item.Value);

    public bool ContainsKey(string key) => _map.ContainsKey(key);

    public void CopyTo(KeyValuePair<string, TValue>[] array, int arrayIndex)
    {
        foreach (var kv in this)
        {
            array[arrayIndex++] = kv;
        }
    }

    public bool Remove(string key)
    {
        if (!_map.Remove(key))
        {
            return false;
        }
        _keys.Remove(key);
        return true;
    }

    public bool Remove(KeyValuePair<string, TValue> item) => Contains(item) && Remove(item.Key);

    public bool TryGetValue(string key, out TValue value)
    {
        if (_map.TryGetValue(key, out var v))
        {
            value = v;
            return true;
        }
        value = default!;
        return false;
    }

    public IEnumerator<KeyValuePair<string, TValue>> GetEnumerator()
    {
        for (int i = 0; i < _keys.Count; i++)
        {
            string k = _keys[i];
            yield return new KeyValuePair<string, TValue>(k, _map[k]);
        }
    }

    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
}

/// <summary>A JSON/YAML object: ordered keys, values are null, bool, long, double, string, JsonMap or List&lt;object?&gt;.</summary>
public sealed class JsonMap : OrderedMap<object?>
{
    public JsonMap()
    {
    }

    public JsonMap(IEnumerable<KeyValuePair<string, object?>> items) : base(items)
    {
    }

    /// <summary>Shallow copy (Python <c>dict(d)</c>).</summary>
    public JsonMap Clone() => new(this);
}
