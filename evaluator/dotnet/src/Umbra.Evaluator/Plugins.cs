using System.Globalization;
using System.Reflection;
using System.Runtime.Loader;

namespace Umbra.Evaluator;

/// <summary>Custom per-call metric (SPEC §13). Results land in <c>cells.metrics.custom.&lt;Id&gt;</c>.</summary>
public interface IUmbraMetric
{
    string Id { get; }

    IDictionary<string, object?> Compute(MetricContext ctx);
}

/// <summary>Everything a custom metric can see about one cell (same fields as the Python MetricContext).</summary>
public sealed class MetricContext
{
    public required string CaseId { get; init; }
    public required string Category { get; init; }
    public required string CorrelationId { get; init; }
    public required int Repetition { get; init; }
    public required string ModelId { get; init; }
    public required string Role { get; init; }
    public required long Status { get; init; }
    public required bool Ok { get; init; }
    public required string Answer { get; init; }
    public required IReadOnlyList<ToolCall> ToolCalls { get; init; }
    public string? ProductionAnswer { get; init; }
    public JsonMap? Expected { get; init; }
    public JsonMap? Request { get; init; }
    public double? LatencyMs { get; init; }
    public long? TokensIn { get; init; }
    public long? TokensOut { get; init; }
    public JsonMap Metrics { get; init; } = new();
}

/// <summary>Loads plugins from <c>path/to/Assembly.dll:Namespace.Type</c> (or <c>AssemblyName:Namespace.Type</c>).</summary>
public static class PluginLoader
{
    private sealed class PluginLoadContext : AssemblyLoadContext
    {
        private readonly AssemblyDependencyResolver? _resolver;
        private readonly string _dir;

        public PluginLoadContext(string pluginPath) : base("umbra-plugin:" + Path.GetFileNameWithoutExtension(pluginPath))
        {
            _dir = Path.GetDirectoryName(pluginPath) ?? ".";
            try
            {
                _resolver = new AssemblyDependencyResolver(pluginPath);
            }
            catch (Exception e) when (e is InvalidOperationException or ArgumentException)
            {
                _resolver = null;
            }
        }

        protected override Assembly? Load(AssemblyName assemblyName)
        {
            // The contract assembly must be shared with the host, otherwise IUmbraMetric would not match.
            if (string.Equals(assemblyName.Name, typeof(IUmbraMetric).Assembly.GetName().Name, StringComparison.Ordinal))
            {
                return null;
            }
            string? path = _resolver?.ResolveAssemblyToPath(assemblyName);
            if (path is null && assemblyName.Name is not null)
            {
                string local = Path.Combine(_dir, assemblyName.Name + ".dll");
                path = File.Exists(local) ? local : null;
            }
            return path is null ? null : LoadFromAssemblyPath(path);
        }

        protected override IntPtr LoadUnmanagedDll(string unmanagedDllName)
        {
            string? path = _resolver?.ResolveUnmanagedDllToPath(unmanagedDllName);
            return path is null ? IntPtr.Zero : LoadUnmanagedDllFromPath(path);
        }
    }

    private static readonly Dictionary<string, Assembly> Loaded = new(StringComparer.Ordinal);
    private static readonly object Gate = new();

    public static IUmbraMetric LoadSpec(string spec)
    {
        int colon = spec.LastIndexOf(':');
        string module = colon >= 0 ? spec.Substring(0, colon) : "";
        string typeName = colon >= 0 ? spec.Substring(colon + 1) : "";
        if (module.Length == 0 || typeName.Length == 0)
        {
            throw new UmbraException($"plugin spec must be 'path/Assembly.dll:Namespace.Type' or 'Assembly:Namespace.Type', got '{spec}'");
        }
        Assembly asm;
        if (module.EndsWith(".py", StringComparison.OrdinalIgnoreCase))
        {
            throw new UmbraException($"plugin '{spec}' is a Python plugin; the .NET evaluator loads .NET assemblies (IUmbraMetric)");
        }
        if (module.EndsWith(".dll", StringComparison.OrdinalIgnoreCase) || module.Contains('/') || module.Contains('\\'))
        {
            string full = Path.GetFullPath(module);
            if (!File.Exists(full))
            {
                throw new FileNotFoundException($"plugin assembly not found: {full}", full);
            }
            lock (Gate)
            {
                if (!Loaded.TryGetValue(full, out Assembly? cached))
                {
                    cached = new PluginLoadContext(full).LoadFromAssemblyPath(full);
                    Loaded[full] = cached;
                }
                asm = cached;
            }
        }
        else
        {
            asm = Assembly.Load(new AssemblyName(module));
        }
        Type type = asm.GetType(typeName, throwOnError: false)
                    ?? throw new UmbraException($"plugin type '{typeName}' not found in {asm.GetName().Name}");
        object? instance = Activator.CreateInstance(type);
        return instance as IUmbraMetric
               ?? throw new UmbraException($"plugin type '{typeName}' does not implement {typeof(IUmbraMetric).FullName}");
    }

    /// <summary>Load, de-duplicate by id (first wins) and sort by id (code point order).</summary>
    public static List<IUmbraMetric> LoadPlugins(IEnumerable<string> specs, IEnumerable<IUmbraMetric>? extra = null)
    {
        var plugins = new List<IUmbraMetric>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (string spec in specs)
        {
            IUmbraMetric p = LoadSpec(spec);
            if (seen.Add(p.Id))
            {
                plugins.Add(p);
            }
        }
        foreach (IUmbraMetric p in extra ?? Enumerable.Empty<IUmbraMetric>())
        {
            if (seen.Add(p.Id))
            {
                plugins.Add(p);
            }
        }
        return plugins.OrderBy(p => p.Id, CodePointComparer.Instance).ToList();
    }

    /// <summary>Run every plugin on one cell; failures become <c>{"error": "Type: message"}</c>.</summary>
    public static JsonMap RunPlugins(IReadOnlyList<IUmbraMetric> plugins, MetricContext ctx)
    {
        var output = new JsonMap();
        foreach (IUmbraMetric p in plugins)
        {
            IEnumerable<KeyValuePair<string, object?>> res;
            try
            {
                res = (IEnumerable<KeyValuePair<string, object?>>?)p.Compute(ctx) ?? new JsonMap();
                res = res.ToList();
            }
            catch (Exception e)
            {
                res = new JsonMap { ["error"] = $"{e.GetType().Name}: {e.Message}" };
            }
            var clean = new JsonMap();
            foreach (var kv in res)
            {
                object? v = kv.Value;
                clean[kv.Key] = v switch
                {
                    double d => (object?)Canonical.Rnd(d, Canonical.DpScore),
                    float f => (object?)Canonical.Rnd(f, Canonical.DpScore),
                    decimal dm => (object?)Canonical.Rnd((double)dm, Canonical.DpScore),
                    null => (object?)null,
                    bool b => (object?)b,
                    string s => (object?)s,
                    _ when Py.IsInteger(v) => (object?)Convert.ToInt64(v, CultureInfo.InvariantCulture),
                    _ => (object?)Convert.ToString(v, CultureInfo.InvariantCulture),
                };
            }
            output[p.Id] = clean;
        }
        return output;
    }
}
