using System.Globalization;
using Umbra.Evaluator.Azure;

namespace Umbra.Evaluator.Cli;

/// <summary>Entry point of <c>umbra-evaluator</c> (run | scoreboard | validate), same flags as the Python CLI.</summary>
public static class Program
{
    public static int Main(string[] args)
    {
        BlobCaptureSource.Register();
        return CliApp.Run(args, Console.Out, Console.Error);
    }
}

/// <summary>Raised for command-line usage errors (argparse exits with status 2).</summary>
public sealed class UsageException : Exception
{
    public UsageException(string message) : base(message)
    {
    }
}

/// <summary>One option of a sub-command.</summary>
public sealed record OptionSpec(string Name, bool IsFlag = false, bool IsInt = false, bool Append = false, bool Required = false, string? Default = null, string Help = "");

/// <summary>Parsed options of one sub-command.</summary>
public sealed class ParsedArgs
{
    public ParsedArgs(string command)
    {
        Command = command;
    }

    public string Command { get; }
    public Dictionary<string, string?> Values { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, List<string>> Lists { get; } = new(StringComparer.Ordinal);
    public HashSet<string> Flags { get; } = new(StringComparer.Ordinal);

    public string? Get(string name) => Values.TryGetValue(name, out string? v) ? v : null;

    public int? GetInt(string name)
    {
        string? v = Get(name);
        return v is null ? null : (int?)(int)Py.ToInt(v);
    }

    public bool Flag(string name) => Flags.Contains(name);

    public List<string> GetList(string name) => Lists.TryGetValue(name, out List<string>? l) ? l : new List<string>();
}

/// <summary>Hand-rolled argparse look-alike (exact or unique-prefix long options, <c>--opt=value</c>, append).</summary>
public static class ArgParser
{
    public const string Prog = "umbra-evaluator";

    public static readonly IReadOnlyDictionary<string, OptionSpec[]> Commands = new Dictionary<string, OptionSpec[]>(StringComparer.Ordinal)
    {
        ["run"] = new[]
        {
            new OptionSpec("--config", Default: "config/umbra.config.yaml"),
            new OptionSpec("--input", Required: true, Help: "file, directory, blob://container/prefix or cosmos://db/container"),
            new OptionSpec("--out", Help: "output directory (default <evaluation.output_dir>/<run-id>)"),
            new OptionSpec("--rubric", Help: "rubric YAML (default judge.rubric from the config)"),
            new OptionSpec("--run-id"),
            new OptionSpec("--dataset", Help: "dataset JSONL joined by case id"),
            new OptionSpec("--mock-judge", IsFlag: true, Help: "deterministic heuristic judge, no network"),
            new OptionSpec("--workers", IsInt: true, Help: "parallel judge calls"),
            new OptionSpec("--limit", IsInt: true, Help: "evaluate only the first N cases"),
            new OptionSpec("--rejudge", IsFlag: true, Help: "ignore and rebuild <out>/judge-cache.jsonl"),
            new OptionSpec("--monthly-requests", IsInt: true, Help: "projected monthly request volume"),
            new OptionSpec("--plugin", Append: true, Help: "custom metric 'path/Assembly.dll:Namespace.Type'"),
            new OptionSpec("--no-entry-points", IsFlag: true, Help: "accepted for parity with Python (no effect in .NET)"),
            new OptionSpec("--no-html", IsFlag: true),
            new OptionSpec("--quiet", IsFlag: true, Help: "no console leaderboard"),
            new OptionSpec("--template", Help: ".NET only: scoreboard template path (default: found by walking up)"),
        },
        ["scoreboard"] = new[]
        {
            new OptionSpec("--results", Required: true),
            new OptionSpec("--out", Help: "output HTML (default: next to results.json)"),
            new OptionSpec("--template", Help: ".NET only: scoreboard template path (default: found by walking up)"),
        },
        ["validate"] = new[]
        {
            new OptionSpec("--results", Required: true),
            new OptionSpec("--schema"),
        },
    };

    public static string Usage(string? command = null)
    {
        if (command is null || !Commands.TryGetValue(command, out OptionSpec[]? specs))
        {
            return $"usage: {Prog} [-h] [--version] {{run,scoreboard,validate}} ...";
        }
        var parts = specs.Select(s =>
        {
            string metavar = s.Name.TrimStart('-').Replace('-', '_').ToUpperInvariant();
            string text = s.IsFlag ? s.Name : $"{s.Name} {metavar}";
            return s.Required ? text : $"[{text}]";
        });
        return $"usage: {Prog} {command} [-h] " + string.Join(" ", parts);
    }

    public static string Help(string? command = null)
    {
        if (command is null || !Commands.TryGetValue(command, out OptionSpec[]? specs))
        {
            return Usage() + "\n\nUMBRA evaluator (.NET)\n\npositional arguments:\n  {run,scoreboard,validate}\n" +
                   "    run                 evaluate captures and write results.json, results.csv and scoreboard.html\n" +
                   "    scoreboard          re-render scoreboard.html from results.json\n" +
                   "    validate            validate results.json against evaluator/schema/results.schema.json\n\n" +
                   "options:\n  -h, --help            show this help message and exit\n  --version             show program's version number and exit";
        }
        var lines = new List<string> { Usage(command), "", "options:", "  -h, --help            show this help message and exit" };
        foreach (OptionSpec s in specs)
        {
            string left = "  " + s.Name + (s.IsFlag ? "" : " " + s.Name.TrimStart('-').Replace('-', '_').ToUpperInvariant());
            lines.Add(s.Help.Length > 0 ? left.PadRight(24) + s.Help : left);
        }
        return string.Join("\n", lines);
    }

    private static bool LooksNegativeNumber(string s) =>
        s.Length > 1 && s[0] == '-' && Py.TryToDouble(s, out _);

    /// <summary>Returns null when help or version was printed.</summary>
    public static ParsedArgs? Parse(string[] args, TextWriter stdout)
    {
        int i = 0;
        while (i < args.Length && args[i].StartsWith('-'))
        {
            string a = args[i];
            if (a is "-h" or "--help" or "--he" or "--hel")
            {
                stdout.WriteLine(Help());
                return null;
            }
            if (a is "--version" or "--v" or "--ve" or "--ver" or "--vers" or "--versi" or "--versio")
            {
                stdout.WriteLine($"{Prog} {Engine.ToolVersion}");
                return null;
            }
            throw new UsageException($"unrecognized arguments: {a}");
        }
        if (i >= args.Length)
        {
            throw new UsageException("the following arguments are required: cmd");
        }
        string command = args[i++];
        if (!Commands.TryGetValue(command, out OptionSpec[]? specs))
        {
            throw new UsageException($"argument cmd: invalid choice: '{command}' (choose from 'run', 'scoreboard', 'validate')");
        }
        var parsed = new ParsedArgs(command);
        var unknown = new List<string>();
        while (i < args.Length)
        {
            string tok = args[i++];
            if (tok is "-h" or "--help")
            {
                stdout.WriteLine(Help(command));
                return null;
            }
            if (!tok.StartsWith("--", StringComparison.Ordinal) || tok == "--")
            {
                unknown.Add(tok);
                continue;
            }
            string name = tok;
            string? inline = null;
            int eq = tok.IndexOf('=');
            if (eq > 0)
            {
                name = tok.Substring(0, eq);
                inline = tok.Substring(eq + 1);
            }
            OptionSpec? spec = specs.FirstOrDefault(s => s.Name == name);
            if (spec is null)
            {
                var matches = specs.Where(s => s.Name.StartsWith(name, StringComparison.Ordinal)).ToList();
                if (matches.Count > 1)
                {
                    throw new UsageException($"ambiguous option: {name} could match {string.Join(", ", matches.Select(m => m.Name))}");
                }
                if ("--help".StartsWith(name, StringComparison.Ordinal) && name.Length > 2 && matches.Count == 0)
                {
                    stdout.WriteLine(Help(command));
                    return null;
                }
                spec = matches.Count == 1 ? matches[0] : null;
            }
            if (spec is null)
            {
                unknown.Add(tok);
                continue;
            }
            string dest = spec.Name;
            if (spec.IsFlag)
            {
                if (inline is not null)
                {
                    throw new UsageException($"argument {spec.Name}: ignored explicit argument '{inline}'");
                }
                parsed.Flags.Add(dest);
                continue;
            }
            string? value = inline;
            if (value is null)
            {
                if (i < args.Length && (!args[i].StartsWith('-') || LooksNegativeNumber(args[i])))
                {
                    value = args[i++];
                }
                else
                {
                    throw new UsageException($"argument {spec.Name}: expected one argument");
                }
            }
            if (spec.IsInt && !Py.TryToInt(value, out _))
            {
                throw new UsageException($"argument {spec.Name}: invalid int value: '{value}'");
            }
            if (spec.Append)
            {
                if (!parsed.Lists.TryGetValue(dest, out List<string>? list))
                {
                    list = new List<string>();
                    parsed.Lists[dest] = list;
                }
                list.Add(value);
            }
            else
            {
                parsed.Values[dest] = value;
            }
        }
        if (unknown.Count > 0)
        {
            throw new UsageException($"unrecognized arguments: {string.Join(" ", unknown)}");
        }
        var missing = specs.Where(s => s.Required && !parsed.Values.ContainsKey(s.Name)).Select(s => s.Name).ToList();
        if (missing.Count > 0)
        {
            throw new UsageException($"the following arguments are required: {string.Join(", ", missing)}");
        }
        foreach (OptionSpec s in specs)
        {
            if (s.Default is not null && !parsed.Values.ContainsKey(s.Name))
            {
                parsed.Values[s.Name] = s.Default;
            }
        }
        return parsed;
    }
}

/// <summary>Command implementations (Python <c>cli.py</c>).</summary>
public static class CliApp
{
    public static int Run(string[] args, TextWriter stdout, TextWriter stderr)
    {
        ParsedArgs? a;
        try
        {
            a = ArgParser.Parse(args, stdout);
        }
        catch (UsageException e)
        {
            string? command = args.FirstOrDefault(x => ArgParser.Commands.ContainsKey(x));
            stderr.WriteLine(ArgParser.Usage(command));
            stderr.WriteLine($"{ArgParser.Prog}{(command is null ? "" : " " + command)}: error: {e.Message}");
            return 2;
        }
        if (a is null)
        {
            return 0;
        }
        try
        {
            return a.Command switch
            {
                "run" => CmdRun(a, stdout, stderr),
                "scoreboard" => CmdScoreboard(a, stderr),
                _ => CmdValidate(a, stdout),
            };
        }
        catch (Exception e) when (e is UmbraException or FileNotFoundException or DirectoryNotFoundException)
        {
            stderr.WriteLine($"error: {e.Message}");
            return 2;
        }
    }

    private static int CmdRun(ParsedArgs a, TextWriter stdout, TextWriter stderr)
    {
        UmbraConfig cfg = ConfigLoader.LoadConfig(a.Get("--config")!);
        string runId = a.Get("--run-id") is { Length: > 0 } rid ? rid : Engine.DefaultRunId();
        string outDir = a.Get("--out") is { Length: > 0 } o
            ? o
            : Path.Combine(cfg.Resolve(Py.Str(Py.Or(cfg.Evaluation.Get("output_dir"), "results"))), runId);
        Directory.CreateDirectory(outDir);
        string? mr = a.Get("--monthly-requests");
        var opts = new RunOptions
        {
            Input = a.Get("--input")!,
            Out = outDir,
            Rubric = a.Get("--rubric"),
            RunId = runId,
            Dataset = a.Get("--dataset"),
            MockJudge = a.Flag("--mock-judge"),
            Workers = a.GetInt("--workers"),
            Limit = a.GetInt("--limit"),
            Rejudge = a.Flag("--rejudge"),
            MonthlyRequests = mr is null ? null : (long?)Py.ToInt(mr),
            Plugins = a.GetList("--plugin"),
            EntryPoints = !a.Flag("--no-entry-points"),
            Log = s => stderr.WriteLine(s),
        };
        JsonMap doc = new Engine(cfg, opts).Run();
        string text = Output.ResultsText(doc);
        string resultsPath = Path.Combine(outDir, "results.json");
        string htmlPath = Path.Combine(outDir, "scoreboard.html");
        File.WriteAllBytes(resultsPath, Py.Utf8NoBom.GetBytes(text));
        File.WriteAllBytes(Path.Combine(outDir, "results.csv"), Py.Utf8NoBom.GetBytes(Output.ResultsCsv(doc)));
        bool noHtml = a.Flag("--no-html");
        if (!noHtml)
        {
            Output.WriteScoreboard(text, htmlPath, new[] { cfg.Root }, a.Get("--template"));
        }
        if (!a.Flag("--quiet"))
        {
            stdout.WriteLine(Output.ConsoleTable(doc));
        }
        stderr.WriteLine($"[umbra] wrote {resultsPath}" + (noHtml ? "" : $" and {htmlPath}"));
        return 0;
    }

    private static int CmdScoreboard(ParsedArgs a, TextWriter stderr)
    {
        string rp = a.Get("--results")!;
        string text = Py.ReadText(rp);
        string outPath = a.Get("--out") is { Length: > 0 } o
            ? o
            : Path.Combine(Path.GetDirectoryName(Path.GetFullPath(rp)) ?? ".", "scoreboard.html");
        string hint = Path.GetDirectoryName(Path.GetFullPath(rp)) ?? ".";
        Output.WriteScoreboard(text, outPath, new[] { hint }, a.Get("--template"));
        stderr.WriteLine($"[umbra] wrote {outPath}");
        return 0;
    }

    public static object? LoadResultsSchema(string? explicitPath, string hint)
    {
        string? p = explicitPath ?? Output.FindRepoFile(Output.SchemaRel, "UMBRA_RESULTS_SCHEMA", new[] { hint });
        if (p is null || !File.Exists(p))
        {
            throw new FileNotFoundException("evaluator/schema/results.schema.json not found (use --schema)");
        }
        return JsonIO.Parse(Py.ReadText(p));
    }

    private static int CmdValidate(ParsedArgs a, TextWriter stdout)
    {
        string rp = a.Get("--results")!;
        object? doc = JsonIO.Parse(Py.ReadText(rp));
        string hint = Path.GetDirectoryName(Path.GetFullPath(rp)) ?? ".";
        List<string> errs = JsonSchemaLite.Validate(doc, LoadResultsSchema(a.Get("--schema"), hint));
        if (errs.Count > 0)
        {
            foreach (string e in errs.Take(50))
            {
                stdout.WriteLine("x " + e);
            }
            stdout.WriteLine($"{errs.Count.ToString(CultureInfo.InvariantCulture)} schema error(s)");
            return 1;
        }
        stdout.WriteLine($"ok: {rp} is a valid umbra-results/v1 document");
        return 0;
    }
}
