using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace Umbra.Emulator;

internal enum ArgKind
{
    Flag,
    Str,
    Int,
    Float,
}

internal enum TokKind
{
    Positional,
    Option,
    Unknown,
}

internal sealed class ArgSpec
{
    public ArgSpec(string flag, ArgKind kind, object? defaultValue, string[]? choices = null)
    {
        Flag = flag;
        Kind = kind;
        Default = defaultValue;
        Choices = choices;
    }

    public string Flag { get; }

    public ArgKind Kind { get; }

    public object? Default { get; }

    public string[]? Choices { get; }
}

/// <summary>argparse exit: text goes to stdout (help / version, code 0) or stderr (usage error, code 2).</summary>
internal sealed class ArgParseExit : Exception
{
    public ArgParseExit(int code, string text, bool toStdout) : base(text)
    {
        Code = code;
        Text = text;
        ToStdout = toStdout;
    }

    public int Code { get; }

    public string Text { get; }

    public bool ToStdout { get; }
}

/// <summary>Minimal argparse emulation (long options, unique-prefix abbreviations, <c>--opt=value</c>,
/// negative-number values, identical error texts).</summary>
internal sealed class SubCommand
{
    private static readonly Regex NegNumber = new(@"^-[0-9]+$|^-[0-9]*\.[0-9]+$", RegexOptions.CultureInvariant);

    public SubCommand(string prog, string usage, string help, ArgSpec[] options, string[] positionals)
    {
        Prog = prog;
        Usage = usage;
        Help = help;
        Options = options;
        Positionals = positionals;
    }

    public string Prog { get; }

    public string Usage { get; }

    public string Help { get; }

    public ArgSpec[] Options { get; }

    public string[] Positionals { get; }

    public ArgParseExit Fail(string message) => new(2, Usage + "\n" + Prog + ": error: " + message + "\n", false);

    /// <summary>argparse <c>_parse_optional</c>; <paramref name="flags"/> lists "-h", "--help" first.</summary>
    public static (TokKind Kind, string? Flag, string? Explicit) Classify(string tok, IReadOnlyList<string> flags, Func<string, Exception> fail)
    {
        if (tok.Length == 0 || tok[0] != '-')
        {
            return (TokKind.Positional, null, null);
        }
        if (flags.Contains(tok))
        {
            return (TokKind.Option, tok, null);
        }
        if (tok.Length == 1)
        {
            return (TokKind.Positional, null, null);
        }
        int eq = tok.IndexOf('=');
        if (eq >= 0 && flags.Contains(tok.Substring(0, eq)))
        {
            return (TokKind.Option, tok.Substring(0, eq), tok.Substring(eq + 1));
        }
        if (tok.StartsWith("--", StringComparison.Ordinal))
        {
            string prefix = eq >= 0 ? tok.Substring(0, eq) : tok;
            string? explicitArg = eq >= 0 ? tok.Substring(eq + 1) : null;
            List<string> matches = flags.Where(f => f.StartsWith(prefix, StringComparison.Ordinal)).ToList();
            if (matches.Count > 1)
            {
                throw fail("ambiguous option: " + prefix + " could match " + string.Join(", ", matches));
            }
            if (matches.Count == 1)
            {
                return (TokKind.Option, matches[0], explicitArg);
            }
        }
        if (NegNumber.IsMatch(tok))
        {
            return (TokKind.Positional, null, null);
        }
        if (tok.Contains(' '))
        {
            return (TokKind.Positional, null, null);
        }
        return (TokKind.Unknown, null, null);
    }

    private List<string> Flags()
    {
        var flags = new List<string> { "-h", "--help" };
        flags.AddRange(Options.Select(o => o.Flag));
        return flags;
    }

    public Dictionary<string, object?> Parse(IReadOnlyList<string> args, List<string> extras)
    {
        var values = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (ArgSpec o in Options)
        {
            values[o.Flag] = o.Default;
        }
        List<string> flags = Flags();
        var classified = args.Select(x => Classify(x, flags, Fail)).ToList();
        var pos = new List<string>();
        bool endOfOptions = false;
        for (int i = 0; i < args.Count; i++)
        {
            string tok = args[i];
            if (endOfOptions)
            {
                pos.Add(tok);
                continue;
            }
            if (tok == "--")
            {
                endOfOptions = true;
                continue;
            }
            (TokKind kind, string? flag, string? explicitArg) = classified[i];
            if (kind == TokKind.Positional)
            {
                pos.Add(tok);
                continue;
            }
            if (kind == TokKind.Unknown)
            {
                extras.Add(tok);
                continue;
            }
            if (flag == "-h" || flag == "--help")
            {
                throw new ArgParseExit(0, Help, true);
            }
            ArgSpec spec = Options.First(o => o.Flag == flag);
            if (spec.Kind == ArgKind.Flag)
            {
                if (explicitArg is not null)
                {
                    throw Fail("argument " + spec.Flag + ": ignored explicit argument " + Py.ReprString(explicitArg));
                }
                values[spec.Flag] = true;
                continue;
            }
            string raw;
            if (explicitArg is not null)
            {
                raw = explicitArg;
            }
            else if (i + 1 < args.Count && args[i + 1] != "--" && classified[i + 1].Kind == TokKind.Positional)
            {
                raw = args[++i];
            }
            else
            {
                throw Fail("argument " + spec.Flag + ": expected one argument");
            }
            values[spec.Flag] = ConvertValue(spec, raw);
        }
        for (int k = 0; k < Positionals.Length && k < pos.Count; k++)
        {
            values[Positionals[k]] = pos[k];
        }
        if (pos.Count < Positionals.Length)
        {
            throw Fail("the following arguments are required: " + string.Join(", ", Positionals.Skip(pos.Count)));
        }
        extras.AddRange(pos.Skip(Positionals.Length));
        return values;
    }

    private object? ConvertValue(ArgSpec spec, string raw)
    {
        object? value;
        switch (spec.Kind)
        {
            case ArgKind.Int:
                if (!Py.TryParseInt(raw, out BigInteger iv))
                {
                    throw Fail("argument " + spec.Flag + ": invalid int value: " + Py.ReprString(raw));
                }
                value = iv;
                break;
            case ArgKind.Float:
                if (!Py.TryParseFloat(raw, out double fv))
                {
                    throw Fail("argument " + spec.Flag + ": invalid float value: " + Py.ReprString(raw));
                }
                value = fv;
                break;
            default:
                value = raw;
                break;
        }
        if (spec.Choices is not null && !spec.Choices.Contains(raw))
        {
            throw Fail("argument " + spec.Flag + ": invalid choice: " + Py.ReprString(raw) + " (choose from " + string.Join(", ", spec.Choices) + ")");
        }
        return value;
    }
}

/// <summary><c>umbra-emulator</c> CLI: run | dry-run | convert (same flags, defaults and messages as <c>cli.py</c>).</summary>
public static class Cli
{
    public const string Version = "1.0.0";
    public const string DefaultDataset = "datasets/contoso-customer-support/cases.jsonl";

    private const string TopUsage = "usage: umbra-emulator [-h] [--version] {run,dry-run,convert} ...";

    private const string TopHelp = @"usage: umbra-emulator [-h] [--version] {run,dry-run,convert} ...

UMBRA traffic emulator (.NET)

positional arguments:
  {run,dry-run,convert}
    run                 replay a dataset through APIM (or production directly)
    dry-run             simulate production + every enabled candidate offline
                        (no Azure)
    convert             CSV / chat-log JSONL -> UMBRA dataset JSONL

options:
  -h, --help            show this help message and exit
  --version             show program's version number and exit
";

    private const string RunUsage = @"usage: umbra-emulator run [-h] [--config CONFIG] [--dataset DATASET]
                          [--endpoint ENDPOINT] [--api-key-env API_KEY_ENV]
                          [--direct] [--concurrency CONCURRENCY] [--rate RATE]
                          [--repeat REPEAT] [--jitter-ms JITTER_MS]
                          [--limit LIMIT]
                          [--token-limit-param {max_tokens,max_completion_tokens}]
                          [--api-version API_VERSION] [--timeout TIMEOUT]
                          [--out OUT] [--ui] [--port PORT]";

    private const string RunHelp = @"usage: umbra-emulator run [-h] [--config CONFIG] [--dataset DATASET]
                          [--endpoint ENDPOINT] [--api-key-env API_KEY_ENV]
                          [--direct] [--concurrency CONCURRENCY] [--rate RATE]
                          [--repeat REPEAT] [--jitter-ms JITTER_MS]
                          [--limit LIMIT]
                          [--token-limit-param {max_tokens,max_completion_tokens}]
                          [--api-version API_VERSION] [--timeout TIMEOUT]
                          [--out OUT] [--ui] [--port PORT]

options:
  -h, --help            show this help message and exit
  --config CONFIG
  --dataset DATASET
  --endpoint ENDPOINT   APIM base URL including the API path, e.g.
                        https://apim.azure-api.net/umbra/openai
  --api-key-env API_KEY_ENV
                        env var holding the APIM subscription key
  --direct              call production Foundry directly (keyless az token)
  --concurrency CONCURRENCY
  --rate RATE           max requests per second
  --repeat REPEAT
  --jitter-ms JITTER_MS
                        random delay before each request, 'max' or 'min-max'
                        (e.g. 0-800)
  --limit LIMIT
  --token-limit-param {max_tokens,max_completion_tokens}
  --api-version API_VERSION
  --timeout TIMEOUT
  --out OUT             directory for the run log
  --ui
  --port PORT
";

    private const string DryRunUsage = @"usage: umbra-emulator dry-run [-h] [--config CONFIG] [--dataset DATASET]
                              [--out OUT] [--seed SEED] [--repeat REPEAT]
                              [--limit LIMIT] [--ui] [--port PORT]";

    private const string DryRunHelp = @"usage: umbra-emulator dry-run [-h] [--config CONFIG] [--dataset DATASET]
                              [--out OUT] [--seed SEED] [--repeat REPEAT]
                              [--limit LIMIT] [--ui] [--port PORT]

options:
  -h, --help         show this help message and exit
  --config CONFIG
  --dataset DATASET
  --out OUT
  --seed SEED
  --repeat REPEAT
  --limit LIMIT
  --ui
  --port PORT
";

    private const string ConvertUsage = "usage: umbra-emulator convert [-h] input output";

    private const string ConvertHelp = @"usage: umbra-emulator convert [-h] input output

positional arguments:
  input
  output

options:
  -h, --help  show this help message and exit
";

    private static readonly string[] TopFlags = { "-h", "--help", "--version" };

    private static string Nl(string s) => s.Replace("\r\n", "\n");

    private static Dictionary<string, SubCommand> Commands() => new(StringComparer.Ordinal)
    {
        ["run"] = new SubCommand("umbra-emulator run", Nl(RunUsage), Nl(RunHelp), new[]
        {
            new ArgSpec("--config", ArgKind.Str, "config/umbra.config.yaml"),
            new ArgSpec("--dataset", ArgKind.Str, DefaultDataset),
            new ArgSpec("--endpoint", ArgKind.Str, null),
            new ArgSpec("--api-key-env", ArgKind.Str, "UMBRA_API_KEY"),
            new ArgSpec("--direct", ArgKind.Flag, false),
            new ArgSpec("--concurrency", ArgKind.Int, new BigInteger(4)),
            new ArgSpec("--rate", ArgKind.Float, null),
            new ArgSpec("--repeat", ArgKind.Int, new BigInteger(1)),
            new ArgSpec("--jitter-ms", ArgKind.Str, "0"),
            new ArgSpec("--limit", ArgKind.Int, null),
            new ArgSpec("--token-limit-param", ArgKind.Str, "max_tokens", new[] { "max_tokens", "max_completion_tokens" }),
            new ArgSpec("--api-version", ArgKind.Str, null),
            new ArgSpec("--timeout", ArgKind.Float, 120.0),
            new ArgSpec("--out", ArgKind.Str, "results/emulator"),
            new ArgSpec("--ui", ArgKind.Flag, false),
            new ArgSpec("--port", ArgKind.Int, new BigInteger(8765)),
        }, Array.Empty<string>()),
        ["dry-run"] = new SubCommand("umbra-emulator dry-run", Nl(DryRunUsage), Nl(DryRunHelp), new[]
        {
            new ArgSpec("--config", ArgKind.Str, "config/umbra.config.yaml"),
            new ArgSpec("--dataset", ArgKind.Str, DefaultDataset),
            new ArgSpec("--out", ArgKind.Str, "captures/dry-run/captures.jsonl"),
            new ArgSpec("--seed", ArgKind.Int, new BigInteger(42)),
            new ArgSpec("--repeat", ArgKind.Int, new BigInteger(1)),
            new ArgSpec("--limit", ArgKind.Int, null),
            new ArgSpec("--ui", ArgKind.Flag, false),
            new ArgSpec("--port", ArgKind.Int, new BigInteger(8765)),
        }, Array.Empty<string>()),
        ["convert"] = new SubCommand("umbra-emulator convert", ConvertUsage, Nl(ConvertHelp), Array.Empty<ArgSpec>(), new[] { "input", "output" }),
    };

    private static ArgParseExit TopFail(string message) => new(2, TopUsage + "\n" + "umbra-emulator: error: " + message + "\n", false);

    private static void Out(string line)
    {
        Console.Out.Write(line + "\n");
        Console.Out.Flush();
    }

    private static string Inv(long v) => v.ToString(CultureInfo.InvariantCulture);

    public static int Main(string[] argv)
    {
        try
        {
            return Dispatch(argv);
        }
        catch (ArgParseExit e)
        {
            TextWriter w = e.ToStdout ? Console.Out : Console.Error;
            w.Write(e.Text);
            w.Flush();
            return e.Code;
        }
        catch (EmulatorError e)
        {
            return Error("error: " + e.Message, 2);
        }
        catch (FileNotFoundException e)
        {
            return Error("error: [Errno 2] No such file or directory: " + Py.ReprString(e.FileName ?? string.Empty), 2);
        }
        catch (DirectoryNotFoundException e)
        {
            return Error("error: " + e.Message, 2);
        }
        catch (DecoderFallbackException e)
        {
            return Error("error: " + e.Message, 2);
        }
        catch (EncoderFallbackException e)
        {
            return Error("error: " + e.Message, 2);
        }
        catch (Exception e)
        {
            return Error("error: " + e.GetType().Name + ": " + e.Message, 1);
        }
    }

    private static int Error(string text, int code)
    {
        Console.Out.Flush();
        Console.Error.Write(text + "\n");
        Console.Error.Flush();
        return code;
    }

    private static int Dispatch(string[] argv)
    {
        var extras = new List<string>();
        string? cmd = null;
        int i = 0;
        var classified = argv.Select(x => SubCommand.Classify(x, TopFlags, TopFail)).ToList();
        for (; i < argv.Length; i++)
        {
            string tok = argv[i];
            if (tok == "--")
            {
                if (i + 1 < argv.Length)
                {
                    cmd = argv[i + 1];
                    i += 2;
                }
                break;
            }
            var (kind, flag, _) = classified[i];
            if (kind == TokKind.Positional)
            {
                cmd = tok;
                i++;
                break;
            }
            if (kind == TokKind.Unknown)
            {
                extras.Add(tok);
                continue;
            }
            if (flag == "--version")
            {
                throw new ArgParseExit(0, "umbra-emulator " + Version + "\n", true);
            }
            throw new ArgParseExit(0, Nl(TopHelp), true);
        }
        if (cmd is null)
        {
            throw TopFail("the following arguments are required: cmd");
        }
        Dictionary<string, SubCommand> commands = Commands();
        if (!commands.TryGetValue(cmd, out SubCommand? sub))
        {
            throw TopFail("argument cmd: invalid choice: " + Py.ReprString(cmd) + " (choose from run, dry-run, convert)");
        }
        Dictionary<string, object?> a = sub.Parse(argv.Skip(i).ToList(), extras);
        if (extras.Count > 0)
        {
            throw TopFail("unrecognized arguments: " + string.Join(" ", extras));
        }
        return cmd switch
        {
            "run" => CmdRun(a),
            "dry-run" => CmdDryRun(a),
            _ => CmdConvert(a),
        };
    }

    private static long ToLong(object? v, string what)
    {
        var b = (BigInteger)v!;
        if (b < long.MinValue || b > long.MaxValue)
        {
            throw new EmulatorError("Python int too large to convert to C ssize_t (" + what + ")");
        }
        return (long)b;
    }

    private static int ToInt(object? v, string what)
    {
        long l = ToLong(v, what);
        if (l < int.MinValue || l > int.MaxValue)
        {
            throw new EmulatorError("Python int too large to convert to C int (" + what + ")");
        }
        return (int)l;
    }

    /// <summary>Python <c>_jitter</c>: "max" or "min-max".</summary>
    public static (long Min, long Max) Jitter(string s)
    {
        static long ParseInt(string x)
        {
            if (!Py.TryParseInt(x, out BigInteger v) || v < long.MinValue || v > long.MaxValue)
            {
                throw new EmulatorError("invalid literal for int() with base 10: " + Py.ReprString(x));
            }
            return (long)v;
        }

        int dash = s.IndexOf('-');
        if (dash >= 0)
        {
            return (ParseInt(s.Substring(0, dash)), ParseInt(s.Substring(dash + 1)));
        }
        return (0, ParseInt(s));
    }

    private static int CmdDryRun(Dictionary<string, object?> a)
    {
        PyDict cfg = Common.LoadConfig((string)a["--config"]!);
        List<object?> cases = Common.LoadDataset((string)a["--dataset"]!);
        if (a["--limit"] is BigInteger limit && !limit.IsZero)
        {
            cases = Py.SliceHead(cases, limit);
        }
        List<SimModel> models = Common.SimModels(cfg);
        var seed = (BigInteger)a["--seed"]!;
        long repeat = ToLong(a["--repeat"], "--repeat");
        var status = new EmulatorStatus();
        UiServer? srv = null;
        if ((bool)a["--ui"]!)
        {
            srv = UiServer.Serve(status, ToInt(a["--port"], "--port"));
        }
        status.Start("dry-run", cases.Count * repeat * models.Count, models.Select(m => m.ModelId));

        void OnRecord(PyDict rec)
        {
            long st = (long)rec["status"]!;
            object? total = Py.DictOrEmpty(rec.Get("latency")).Get("total_ms");
            status.Record((string)rec["model_id"]!, st >= 200 && st < 300, total as double?);
        }

        List<PyDict> records = DryRun.Simulate(cfg, models, cases, seed, repeat, OnRecord);
        string outPath = (string)a["--out"]!;
        string outShown = Py.PathStr(outPath);
        Py.EnsureParentDirectory(outPath);
        var sb = new StringBuilder();
        foreach (PyDict r in records)
        {
            sb.Append(DryRun.RecordLine(r)).Append('\n');
        }
        File.WriteAllBytes(outPath, Py.StrictUtf8.GetBytes(sb.ToString()));
        status.Finish(outShown);
        PyDict snap = status.Snapshot();
        Out("[emulator] dry-run: " + Inv(cases.Count) + " cases x " + Inv(repeat) + " repeat x " + Inv(models.Count) + " models = "
            + Inv(records.Count) + " records -> " + outShown);
        foreach (KeyValuePair<string, object?> kv in (PyDict)snap["models"]!)
        {
            var m = (PyDict)kv.Value!;
            Out("  " + Py.PadRightCp(kv.Key, 16) + " ok " + Py.PadLeftCp(Py.Str(m["ok"]), 4) + "  errors " + Py.PadLeftCp(Py.Str(m["errors"]), 3)
                + "  p50 " + Py.Str(m["p50"]) + " ms  p95 " + Py.Str(m["p95"]) + " ms");
        }
        if (srv is not null)
        {
            Out("[emulator] UI still running - press Ctrl+C to exit");
            using var stop = new ManualResetEventSlim(false);
            ConsoleCancelEventHandler handler = (_, e) =>
            {
                e.Cancel = true;
                stop.Set();
            };
            Console.CancelKeyPress += handler;
            stop.Wait();
            Console.CancelKeyPress -= handler;
            srv.Dispose();
        }
        return 0;
    }

    private static int CmdRun(Dictionary<string, object?> a)
    {
        PyDict cfg = Common.LoadConfig((string)a["--config"]!);
        List<object?> cases = Common.LoadDataset((string)a["--dataset"]!);
        var status = new EmulatorStatus();
        UiServer? srv = null;
        if ((bool)a["--ui"]!)
        {
            srv = UiServer.Serve(status, ToInt(a["--port"], "--port"));
        }
        var options = new RunOptions
        {
            Endpoint = (string?)a["--endpoint"],
            ApiKeyEnv = (string)a["--api-key-env"]!,
            Direct = (bool)a["--direct"]!,
            Concurrency = ToInt(a["--concurrency"], "--concurrency"),
            Rate = a["--rate"] as double?,
            Repeat = ToLong(a["--repeat"], "--repeat"),
            JitterMs = Jitter((string)a["--jitter-ms"]!),
            Limit = a["--limit"] as BigInteger?,
            TokenParam = (string)a["--token-limit-param"]!,
            ApiVersion = (string?)a["--api-version"],
            OutDir = (string)a["--out"]!,
            Timeout = (double)a["--timeout"]!,
        };
        Runner.RunLive(cfg, cases, options, status);
        srv?.Dispose();
        return 0;
    }

    private static int CmdConvert(Dictionary<string, object?> a)
    {
        string output = (string)a["output"]!;
        int n = DatasetConverter.Convert((string)a["input"]!, output);
        Out("[emulator] converted " + n.ToString(CultureInfo.InvariantCulture) + " cases -> " + output);
        return 0;
    }
}
