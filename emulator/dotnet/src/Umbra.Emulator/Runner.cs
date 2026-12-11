using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Numerics;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Umbra.Emulator;

/// <summary>Global requests-per-second limiter (port of <c>RateLimiter</c>).</summary>
public sealed class RateLimiter
{
    private readonly double _interval;
    private readonly object _lock = new();
    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private double _nextAt;

    public RateLimiter(double? rps)
    {
        _interval = rps is double r && r > 0 ? 1.0 / r : 0.0;
    }

    public async Task WaitAsync()
    {
        if (_interval == 0.0)
        {
            return;
        }
        double at;
        lock (_lock)
        {
            double now = _clock.Elapsed.TotalSeconds;
            at = Math.Max(now, _nextAt);
            _nextAt = at + _interval;
        }
        double delay = at - _clock.Elapsed.TotalSeconds;
        if (delay > 0)
        {
            await Task.Delay(TimeSpan.FromSeconds(delay)).ConfigureAwait(false);
        }
    }
}

public sealed class RunOptions
{
    public string? Endpoint { get; set; }

    public string ApiKeyEnv { get; set; } = "UMBRA_API_KEY";

    public bool Direct { get; set; }

    public int Concurrency { get; set; } = 4;

    public double? Rate { get; set; }

    public long Repeat { get; set; } = 1;

    public (long Min, long Max) JitterMs { get; set; } = (0, 0);

    public BigInteger? Limit { get; set; }

    public string TokenParam { get; set; } = "max_tokens";

    public string? ApiVersion { get; set; }

    public string OutDir { get; set; } = "results/emulator";

    public double Timeout { get; set; } = 120.0;

    public BigInteger Seed { get; set; } = 42;
}

/// <summary>Live traffic emulator: replays a dataset through APIM (or production Foundry directly); port of <c>runner.py</c>.</summary>
public static class Runner
{
    public const string CognitiveScope = "https://cognitiveservices.azure.com";

    private static readonly object TokenLock = new();

    public static string AzToken()
    {
        const string message = "--direct needs 'az login' (keyless Entra ID token for Cognitive Services)";
        var psi = new ProcessStartInfo
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        if (OperatingSystem.IsWindows())
        {
            psi.FileName = "cmd.exe";
            psi.ArgumentList.Add("/c");
            psi.ArgumentList.Add("az");
        }
        else
        {
            psi.FileName = "az";
        }
        foreach (string a in new[] { "account", "get-access-token", "--resource", CognitiveScope, "--query", "accessToken", "-o", "tsv" })
        {
            psi.ArgumentList.Add(a);
        }
        try
        {
            using Process proc = Process.Start(psi) ?? throw new EmulatorError(message);
            Task<string> stderr = proc.StandardError.ReadToEndAsync();
            string stdout = proc.StandardOutput.ReadToEnd();
            proc.WaitForExit();
            stderr.Wait();
            if (proc.ExitCode != 0)
            {
                throw new EmulatorError(message);
            }
            return Py.Strip(stdout);
        }
        catch (Win32Exception e)
        {
            throw new EmulatorError(message, e);
        }
    }

    public static string TargetUrl(PyDict cfg, string? endpoint, bool direct, string? apiVersion)
    {
        PyDict prod = Py.DictOrEmpty(cfg.Get("production"));
        string dep = Py.Str(Py.Or(prod.Get("deployment_name"), prod.Get("model_name"), string.Empty));
        string ver = !string.IsNullOrEmpty(apiVersion) ? apiVersion : Py.Str(Py.Or(prod.Get("api_version"), "2024-10-21"));
        if (direct)
        {
            if (Py.Equal(prod.Get("type"), "external") && Py.Truthy(prod.Get("base_url")))
            {
                return Py.Str(prod.Get("base_url")).TrimEnd('/') + "/chat/completions";
            }
            object? account = prod.Get("foundry_account_name");
            if (!Py.Truthy(account))
            {
                throw new EmulatorError("--direct needs production.foundry_account_name");
            }
            return "https://" + Py.Str(account) + ".openai.azure.com/openai/deployments/" + dep + "/chat/completions?api-version=" + ver;
        }
        if (string.IsNullOrEmpty(endpoint))
        {
            throw new EmulatorError("--endpoint is required (APIM base URL including the API path), or use --direct");
        }
        if (endpoint.Contains("/chat/completions", StringComparison.Ordinal))
        {
            return endpoint;
        }
        return endpoint.TrimEnd('/') + "/deployments/" + dep + "/chat/completions?api-version=" + ver;
    }

    private static string ExceptionText(Exception e) => e switch
    {
        OperationCanceledException => "TimeoutError: timed out",
        HttpRequestException h => "URLError: <urlopen error " + (h.InnerException?.Message ?? h.Message) + ">",
        EmulatorError j => "JSONDecodeError: " + j.Message,
        DecoderFallbackException d => "UnicodeDecodeError: " + d.Message,
        _ => e.GetType().Name + ": " + e.Message,
    };

    public static string RunLive(PyDict cfg, IReadOnlyList<object?> cases, RunOptions o, EmulatorStatus status, HttpClient? client = null)
    {
        return RunLiveAsync(cfg, cases, o, status, client).GetAwaiter().GetResult();
    }

    public static async Task<string> RunLiveAsync(PyDict cfg, IReadOnlyList<object?> cases, RunOptions o, EmulatorStatus status, HttpClient? client = null)
    {
        string url = TargetUrl(cfg, o.Endpoint, o.Direct, o.ApiVersion);
        IReadOnlyList<object?> sel = o.Limit is BigInteger lim && !lim.IsZero ? Py.SliceHead(cases, lim) : cases;
        var jobs = new List<(PyDict Case, long Rep)>();
        for (long rep = 0; rep < o.Repeat; rep++)
        {
            foreach (object? c in sel)
            {
                jobs.Add((Py.AsDict(c), rep));
            }
        }
        status.Start("live", jobs.Count, new[] { "production" });
        string runId = "emu-" + DateTime.UtcNow.ToString("yyyyMMdd'-'HHmmss", CultureInfo.InvariantCulture);
        Directory.CreateDirectory(o.OutDir);
        string logPath = Path.Combine(o.OutDir, runId + ".jsonl");
        string logShown = Py.PathStr(logPath);
        object logLock = new();
        var limiter = new RateLimiter(o.Rate);
        var rng = new PyRandom(o.Seed);
        double[] jitters = jobs.Select(_ => o.JitterMs.Max > 0 ? rng.Uniform(o.JitterMs.Min, o.JitterMs.Max) / 1000.0 : 0.0).ToArray();
        string? token = null;
        string? key = Environment.GetEnvironmentVariable(string.IsNullOrEmpty(o.ApiKeyEnv) ? "UMBRA_API_KEY" : o.ApiKeyEnv);
        if (!o.Direct && string.IsNullOrEmpty(key))
        {
            Console.Error.Write("[emulator] warning: " + o.ApiKeyEnv + " is not set; calling without api-key\n");
            Console.Error.Flush();
        }
        int counter = 0;
        var utf8 = new UTF8Encoding(false);
        TimeSpan timeout = TimeSpan.FromSeconds(Math.Min(Math.Max(o.Timeout, 0.001), 86400.0 * 365));
        bool ownClient = client is null;
        HttpClient http = client ?? new HttpClient { Timeout = System.Threading.Timeout.InfiniteTimeSpan };
        try
        {
            async Task One(int idx)
            {
                (PyDict c, long rep) = jobs[idx];
                if (jitters[idx] != 0.0)
                {
                    await Task.Delay(TimeSpan.FromSeconds(jitters[idx])).ConfigureAwait(false);
                }
                await limiter.WaitAsync().ConfigureAwait(false);
                string corr = Guid.NewGuid().ToString();
                string caseId = Py.Str(c.Get("id"));
                var headers = new List<KeyValuePair<string, string>>
                {
                    new("x-umbra-case-id", caseId),
                    new("x-umbra-correlation-id", corr),
                    new("x-eval-item-id", caseId),
                    new("x-client-app", "umbra-emulator"),
                };
                if (o.Direct)
                {
                    lock (TokenLock)
                    {
                        token ??= AzToken();
                    }
                    headers.Add(new("Authorization", "Bearer " + token));
                }
                else if (!string.IsNullOrEmpty(key))
                {
                    headers.Add(new("api-key", key));
                }
                byte[] body = Encoding.UTF8.GetBytes(PyJson.Dumps(Common.RequestBody(c, null, o.TokenParam), ensureAscii: true));
                var sw = Stopwatch.StartNew();
                long statusCode = 0;
                string? err = null;
                object? usage = null;
                object? preview = null;
                try
                {
                    using var req = new HttpRequestMessage(HttpMethod.Post, url);
                    req.Content = new ByteArrayContent(body);
                    req.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
                    foreach (KeyValuePair<string, string> h in headers)
                    {
                        req.Headers.TryAddWithoutValidation(h.Key, h.Value);
                    }
                    using var cts = new CancellationTokenSource(timeout);
                    using HttpResponseMessage resp = await http.SendAsync(req, HttpCompletionOption.ResponseContentRead, cts.Token).ConfigureAwait(false);
                    int code = (int)resp.StatusCode;
                    statusCode = code;
                    byte[] data = await resp.Content.ReadAsByteArrayAsync(cts.Token).ConfigureAwait(false);
                    if (code >= 200 && code < 300)
                    {
                        PyDict d = Py.AsDict(PyJson.Loads(Py.StrictUtf8.GetString(data)));
                        usage = d.Get("usage");
                        object? choices = Py.Or(d.Get("choices"), new List<object?> { new PyDict() });
                        List<object?> choiceList = choices as List<object?> ?? throw new InvalidOperationException("choices is not a list");
                        PyDict msg = Py.DictOrEmpty(Py.AsDict(choiceList[0]).Get("message"));
                        object? pv = Py.Or(msg.Get("content"), PyJson.Dumps(msg.Get("tool_calls"), ensureAscii: true), string.Empty);
                        preview = pv switch
                        {
                            string ps => Py.HeadCp(ps, 160),
                            List<object?> pl => pl.Take(160).ToList(),
                            _ => pv,
                        };
                    }
                    else
                    {
                        err = Py.HeadCp(Encoding.UTF8.GetString(data), 300);
                    }
                }
                catch (Exception e)
                {
                    err = ExceptionText(e);
                }
                double ms = sw.Elapsed.TotalMilliseconds;
                bool ok = statusCode >= 200 && statusCode < 300;
                status.Record("production", ok, ms);
                var rec = new PyDict
                {
                    { "timestamp", DateTime.UtcNow.ToString("yyyy'-'MM'-'dd'T'HH':'mm':'ss'.'fff", CultureInfo.InvariantCulture) + "Z" },
                    { "case_id", c.Get("id") },
                    { "repetition", rep },
                    { "correlation_id", corr },
                    { "status", statusCode },
                    { "latency_ms", PyFloat.PyRound(ms, 1) },
                    { "usage", usage },
                    { "error", err },
                    { "preview", preview },
                };
                lock (logLock)
                {
                    counter++;
                    File.AppendAllText(logPath, PyJson.Dumps(rec, ensureAscii: false) + "\n", utf8);
                    string mark = ok ? "ok " : "ERR";
                    string line = "[" + Py.PadLeftCp(counter.ToString(CultureInfo.InvariantCulture), 5) + "/" + jobs.Count.ToString(CultureInfo.InvariantCulture) + "] "
                        + mark + " " + Py.PadLeftCp(statusCode.ToString(CultureInfo.InvariantCulture), 3) + " "
                        + Py.PadLeftCp(PyFloat.FormatFixed(ms, 0), 8) + " ms  " + caseId + "#" + rep.ToString(CultureInfo.InvariantCulture)
                        + (string.IsNullOrEmpty(err) ? string.Empty : "  " + Py.HeadCp(err, 80));
                    Console.Out.Write(line + "\n");
                    Console.Out.Flush();
                }
            }

            var options = new ParallelOptions { MaxDegreeOfParallelism = Math.Max(1, o.Concurrency) };
            await Parallel.ForEachAsync(Enumerable.Range(0, jobs.Count), options, async (idx, _) => await One(idx).ConfigureAwait(false)).ConfigureAwait(false);
        }
        finally
        {
            if (ownClient)
            {
                http.Dispose();
            }
        }
        status.Finish();
        var s = (PyDict)((PyDict)status.Snapshot()["models"]!)["production"]!;
        Console.Out.Write("[emulator] done: " + Py.Str(s["ok"]) + " ok, " + Py.Str(s["errors"]) + " errors; p50 " + Py.Str(s["p50"])
            + " ms, p95 " + Py.Str(s["p95"]) + " ms; log " + logShown + "\n");
        Console.Out.Flush();
        return logPath;
    }
}
