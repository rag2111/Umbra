using System;
using System.IO;

namespace Umbra.Emulator.Tests;

internal static class TestPaths
{
    private static readonly Lazy<string> RootLazy = new(FindRoot);

    /// <summary>Repository root (directory holding <c>config/umbra.config.yaml</c>).</summary>
    public static string Root => RootLazy.Value;

    public static string Config => Path.Combine(Root, "config", "umbra.config.yaml");

    public static string Dataset => Path.Combine(Root, "datasets", "contoso-customer-support", "cases.jsonl");

    public static string Golden
    {
        get
        {
            string inRepo = Path.Combine(Root, "emulator", "dotnet", "tests", "Umbra.Emulator.Tests", "golden", "captures-seed42-r2.jsonl");
            return File.Exists(inRepo) ? inRepo : Path.Combine(AppContext.BaseDirectory, "golden", "captures-seed42-r2.jsonl");
        }
    }

    /// <summary>Fresh scratch directory below the test output directory (never the system temp directory).</summary>
    public static string Scratch(string name)
    {
        string dir = Path.Combine(AppContext.BaseDirectory, "scratch", name + "-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static string FindRoot()
    {
        for (DirectoryInfo? d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            if (File.Exists(Path.Combine(d.FullName, "config", "umbra.config.yaml"))
                && Directory.Exists(Path.Combine(d.FullName, "datasets")))
            {
                return d.FullName;
            }
        }
        throw new InvalidOperationException("repository root (config/umbra.config.yaml) not found above " + AppContext.BaseDirectory);
    }
}
