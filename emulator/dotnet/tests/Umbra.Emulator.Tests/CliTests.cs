using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Xunit;

namespace Umbra.Emulator.Tests;

/// <summary>Every test that touches <see cref="Console"/> lives in this class so they never run in parallel.</summary>
public class CliTests
{
    private static readonly object ConsoleLock = new();

    private static (int Code, string Out, string Err) Run(params string[] args)
    {
        lock (ConsoleLock)
        {
            TextWriter oldOut = Console.Out;
            TextWriter oldErr = Console.Error;
            var o = new StringWriter();
            var e = new StringWriter();
            Console.SetOut(o);
            Console.SetError(e);
            try
            {
                int code = Cli.Main(args);
                return (code, o.ToString(), e.ToString());
            }
            finally
            {
                Console.SetOut(oldOut);
                Console.SetError(oldErr);
            }
        }
    }

    [Fact]
    public void DryRunCliWritesGoldenBytes()
    {
        string dir = TestPaths.Scratch("cli");
        string outPath = Path.Combine(dir, "nested", "captures.jsonl");
        var r = Run("dry-run", "--config", TestPaths.Config, "--dataset", TestPaths.Dataset, "--out", outPath, "--seed", "42", "--repeat", "2");
        Assert.Equal(0, r.Code);
        Assert.Equal(File.ReadAllBytes(TestPaths.Golden), File.ReadAllBytes(outPath));
        string[] lines = r.Out.Split('\n');
        Assert.StartsWith("[emulator] dry-run: 67 cases x 2 repeat x 5 models = 670 records -> ", lines[0]);
        Assert.Equal("  production       ok  132  errors   2  p50 1530.1 ms  p95 2094.9 ms", lines[1]);
        Assert.Equal("  vllm-onprem      ok  131  errors   3  p50 1202.2 ms  p95 1763.8 ms", lines[5]);
    }

    [Fact]
    public void DryRunCliIsDeterministicWithLimitAndPrefixOptions()
    {
        string dir = TestPaths.Scratch("cli-limit");
        var outputs = new List<byte[]>();
        foreach (string n in new[] { "a", "b" })
        {
            string p = Path.Combine(dir, n, "captures.jsonl");
            var r = Run("dry-run", "--conf", TestPaths.Config, "--dataset=" + TestPaths.Dataset, "--out", p, "--seed", "42", "--rep", "1", "--limit", "10");
            Assert.Equal(0, r.Code);
            outputs.Add(File.ReadAllBytes(p));
        }
        Assert.Equal(outputs[0], outputs[1]);
        string first = Encoding.UTF8.GetString(outputs[0]).Split('\n')[0];
        Assert.Equal("umbra-capture/v1", ((PyDict)PyJson.Loads(first)!)["schema"]);
        Assert.Equal(50, Encoding.UTF8.GetString(outputs[0]).Count(ch => ch == '\n'));
    }

    [Fact]
    public void ArgparseMessagesMatchPython()
    {
        var none = Run();
        Assert.Equal(2, none.Code);
        Assert.Equal("usage: umbra-emulator [-h] [--version] {run,dry-run,convert} ...\numbra-emulator: error: the following arguments are required: cmd\n", none.Err);

        var bad = Run("foo");
        Assert.EndsWith("umbra-emulator: error: argument cmd: invalid choice: 'foo' (choose from run, dry-run, convert)\n", bad.Err);

        var seed = Run("dry-run", "--seed", "x");
        Assert.Equal(2, seed.Code);
        Assert.Equal(
            "usage: umbra-emulator dry-run [-h] [--config CONFIG] [--dataset DATASET]\n"
            + "                              [--out OUT] [--seed SEED] [--repeat REPEAT]\n"
            + "                              [--limit LIMIT] [--ui] [--port PORT]\n"
            + "umbra-emulator dry-run: error: argument --seed: invalid int value: 'x'\n",
            seed.Err);

        Assert.EndsWith("umbra-emulator: error: unrecognized arguments: --bogus\n", Run("dry-run", "--bogus").Err);
        Assert.EndsWith("umbra-emulator: error: unrecognized arguments: --api\n", Run("dry-run", "--api").Err);
        Assert.Equal("usage: umbra-emulator convert [-h] input output\numbra-emulator convert: error: the following arguments are required: output\n", Run("convert", "a").Err);
        Assert.EndsWith("error: argument --token-limit-param: invalid choice: 'x' (choose from max_tokens, max_completion_tokens)\n", Run("run", "--token-limit-param", "x").Err);
        Assert.EndsWith("error: argument --ui: ignored explicit argument '1'\n", Run("dry-run", "--ui=1").Err);
        Assert.EndsWith("error: argument --seed: expected one argument\n", Run("dry-run", "--seed").Err);
        Assert.Equal("error: [Errno 2] No such file or directory: 'no/such/config.yaml'\n", Run("dry-run", "--config", "no/such/config.yaml").Err);

        var version = Run("--version");
        Assert.Equal(0, version.Code);
        Assert.Equal("umbra-emulator 1.0.0\n", version.Out);
        var help = Run("convert", "-h");
        Assert.Equal(0, help.Code);
        Assert.StartsWith("usage: umbra-emulator convert [-h] input output\n\npositional arguments:", help.Out);
    }

    [Fact]
    public void TargetUrl()
    {
        PyDict cfg = Common.LoadConfig(TestPaths.Config);
        Assert.Equal("https://apim.example.net/umbra/openai/deployments/gpt-4o-prod/chat/completions?api-version=2024-10-21",
            Runner.TargetUrl(cfg, "https://apim.example.net/umbra/openai/", false, null));
        Assert.StartsWith("https://my-foundry.openai.azure.com/openai/deployments/gpt-4o-prod/", Runner.TargetUrl(cfg, null, true, "2025-01-01"));
        Assert.Equal("https://x/chat/completions?a=1", Runner.TargetUrl(cfg, "https://x/chat/completions?a=1", false, null));
        Assert.Throws<EmulatorError>(() => Runner.TargetUrl(cfg, null, false, null));
        Assert.Equal((0L, 800L), Cli.Jitter("0-800"));
        Assert.Equal((0L, 250L), Cli.Jitter("250"));
        Assert.Throws<EmulatorError>(() => Cli.Jitter("-5"));
    }

    private static int FreePort()
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        int port = ((IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }

    [Fact]
    public void RunAgainstStub()
    {
        int port = FreePort();
        using var listener = new HttpListener();
        listener.Prefixes.Add("http://127.0.0.1:" + port + "/");
        listener.Start();
        var seen = new ConcurrentQueue<(Dictionary<string, string> Headers, string Body, string Path)>();
        using var cts = new CancellationTokenSource();
        Task server = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested)
            {
                HttpListenerContext ctx;
                try
                {
                    ctx = await listener.GetContextAsync();
                }
                catch (Exception)
                {
                    return;
                }
                string body;
                using (var reader = new StreamReader(ctx.Request.InputStream, Encoding.UTF8))
                {
                    body = await reader.ReadToEndAsync();
                }
                var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (string? k in ctx.Request.Headers.AllKeys)
                {
                    if (k is not null)
                    {
                        headers[k] = ctx.Request.Headers[k] ?? string.Empty;
                    }
                }
                seen.Enqueue((headers, body, ctx.Request.RawUrl ?? string.Empty));
                byte[] answer = Encoding.UTF8.GetBytes("{\"choices\": [{\"message\": {\"content\": \"hi\"}}], \"usage\": {\"prompt_tokens\": 1, \"completion_tokens\": 1}}");
                ctx.Response.StatusCode = 200;
                ctx.Response.ContentType = "application/json";
                ctx.Response.ContentLength64 = answer.Length;
                await ctx.Response.OutputStream.WriteAsync(answer);
                ctx.Response.Close();
            }
        });
        string outDir = TestPaths.Scratch("live");
        Environment.SetEnvironmentVariable("UMBRA_TEST_KEY", "secret");
        (int Code, string Out, string Err) r;
        try
        {
            r = Run("run", "--config", TestPaths.Config, "--dataset", TestPaths.Dataset, "--endpoint", "http://127.0.0.1:" + port + "/umbra/openai",
                "--api-key-env", "UMBRA_TEST_KEY", "--limit", "3", "--repeat", "2", "--concurrency", "2", "--token-limit-param", "max_completion_tokens",
                "--out", outDir);
        }
        finally
        {
            cts.Cancel();
            listener.Stop();
        }
        Assert.Equal(0, r.Code);
        Assert.Equal(6, seen.Count);
        var first = seen.ToArray()[0];
        Assert.Equal("secret", first.Headers["api-key"]);
        Assert.Equal("umbra-emulator", first.Headers["x-client-app"]);
        Assert.True(first.Headers.ContainsKey("x-umbra-case-id"));
        Assert.True(first.Headers.ContainsKey("x-umbra-correlation-id"));
        Assert.Contains("\"max_completion_tokens\": ", first.Body);
        Assert.StartsWith("/umbra/openai/deployments/gpt-4o-prod/chat/completions", first.Path);
        string[] logs = Directory.GetFiles(outDir, "*.jsonl");
        Assert.Single(logs);
        string[] lines = File.ReadAllText(logs[0]).Split('\n', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(6, lines.Length);
        var rec = (PyDict)PyJson.Loads(lines[0])!;
        Assert.Equal(new[] { "timestamp", "case_id", "repetition", "correlation_id", "status", "latency_ms", "usage", "error", "preview" }, rec.Keys.ToArray());
        Assert.Equal(200L, rec["status"]);
        Assert.Equal("hi", rec["preview"]);
        Assert.Contains("[emulator] done: 6 ok, 0 errors;", r.Out);
    }
}
