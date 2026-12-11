using Umbra.Evaluator;

[assembly: CollectionBehavior(DisableTestParallelization = true)]

namespace Umbra.Evaluator.Tests;

/// <summary>Repository paths used by the tests (the repo root is found by walking up to config/umbra.config.yaml).</summary>
internal static class TestPaths
{
    private static readonly Lazy<string> RootLazy = new(FindRoot);

    public static string Root => RootLazy.Value;

    public static string Config => Path.Combine(Root, "config", "umbra.config.yaml");

    public static string Dataset => Path.Combine(Root, "datasets", "contoso-customer-support", "cases.jsonl");

    public static string DefaultRubric => Path.Combine(Root, "config", "rubrics", "default.yaml");

    public static string StrictRubric => Path.Combine(Root, "config", "rubrics", "strict-json.yaml");

    public static string ResultsSchema => Path.Combine(Root, "evaluator", "schema", "results.schema.json");

    public static string Golden => Path.Combine(Root, "evaluator", "dotnet", "tests", "Umbra.Evaluator.Tests", "golden");

    /// <summary>Scratch directory under the build output (never /tmp).</summary>
    public static string Scratch(string name)
    {
        string dir = Path.Combine(AppContext.BaseDirectory, "scratch", name);
        if (Directory.Exists(dir))
        {
            Directory.Delete(dir, recursive: true);
        }
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static string FindRoot()
    {
        foreach (string start in new[] { AppContext.BaseDirectory, Directory.GetCurrentDirectory() })
        {
            DirectoryInfo? d = new(start);
            while (d is not null)
            {
                if (File.Exists(Path.Combine(d.FullName, "config", "umbra.config.yaml")) &&
                    Directory.Exists(Path.Combine(d.FullName, "evaluator")))
                {
                    return d.FullName;
                }
                d = d.Parent;
            }
        }
        throw new InvalidOperationException("repository root (config/umbra.config.yaml) not found");
    }

    public static JsonMap J(string json) => (JsonMap)JsonIO.Parse(json)!;

    public static List<object?> L(string json) => (List<object?>)JsonIO.Parse(json)!;
}
