# UMBRA evaluator — .NET 8 port

A 1:1 port of the Python reference evaluator (`evaluator/python/src/umbra_evaluator`) to .NET 8, normative
behaviour in [`../SPEC.md`](../SPEC.md). Given the same config, rubric, dataset, captures, flags and
`UMBRA_FIXED_NOW`, with the mock judge (or a warm judge cache), it writes `results.json`, `results.csv` and
`scoreboard.html` that are byte-identical to the Python output except the `tool` object
(`"language": "dotnet"`).

## Layout

| Path | Content |
|---|---|
| `Umbra.Evaluator.sln` | solution (5 projects) |
| `Directory.Build.props` | `net8.0`, nullable, `LangVersion latest`, implicit usings, invariant globalization |
| `src/Umbra.Evaluator` | core library, **no package dependencies** (one C# file per Python module, see below) |
| `src/Umbra.Evaluator.Azure` | optional `blob://` input (Azure.Storage.Blobs 12.23.0, Azure.Identity 1.13.1) |
| `src/Umbra.Evaluator.Cli` | console app, assembly name `umbra-evaluator` (`run` / `scoreboard` / `validate`) |
| `tests/Umbra.Evaluator.Tests` | xUnit tests + golden parity data (`golden/`) |
| `examples/WordCountMetric` | example custom metric plugin |
| `tools/csharp_lint.py` | stdlib-only static checks (brace balance, namespaces, duplicate types, `new T(`, `Type.Member`) |

Module map: `canonical.py` → `Canonical.cs` (+ `JsonIO.cs` parser, `OrderedMap.cs`), `textutil.py` → `TextUtil.cs`,
`similarity.py` → `Similarity.cs`, `stats.py` → `Stats.cs`, `pricing.py` → `Pricing.cs`, `config.py` → `Config.cs`
(+ `MiniYaml.cs`), `dataset.py` → `Dataset.cs`, `loader.py` → `Loader.cs`, `jsonschema_lite.py` → `JsonSchemaLite.cs`,
`metrics.py` → `Metrics.cs`, `judge.py` → `Judge.cs`, `plugins.py` → `Plugins.cs`, `aggregate.py` → `Aggregate.cs`,
`output.py` → `Output.cs`, `engine.py` → `Engine.cs` (class `Engine`), `cli.py` → `Umbra.Evaluator.Cli/Program.cs`.
`Py.cs` holds the Python-semantics helpers (truthiness, `str()`, `float()`/`int()`, code-point lengths, `splitlines`).

## Build, run, test

```bash
cd evaluator/dotnet
dotnet build -c Release
# offline demo on the golden captures (same command as the Python sample in evaluator/README.md)
UMBRA_FIXED_NOW=2026-12-11T09:00:00Z dotnet run -c Release --project src/Umbra.Evaluator.Cli -- run \
    --config ../../config/umbra.config.yaml \
    --input tests/Umbra.Evaluator.Tests/golden/captures-seed42-r2.jsonl \
    --out ../../results/sample-dry-run-dotnet --run-id sample-dry-run --mock-judge --monthly-requests 4000000
dotnet test                                   # unit + golden parity tests
python3 tools/csharp_lint.py                  # static checks, no SDK needed
```

The published binary is `umbra-evaluator` (`dotnet publish src/Umbra.Evaluator.Cli -c Release`).

## Command line

Same commands and flags as `python -m umbra_evaluator` (argparse-style: unique prefixes and `--flag=value` work):

* `run --input <file|dir|blob://container/prefix> [--config config/umbra.config.yaml] [--out DIR] [--rubric FILE]
  [--run-id ID] [--dataset FILE] [--mock-judge] [--workers N] [--limit N] [--rejudge] [--monthly-requests N]
  [--plugin SPEC]... [--no-entry-points] [--no-html] [--quiet]`
* `scoreboard --results results.json [--out scoreboard.html]`
* `validate --results results.json [--schema results.schema.json]`

.NET-only extra: `--template PATH` (run / scoreboard) overrides the scoreboard template lookup.
`--no-entry-points` is accepted for parity and has no effect (.NET has no entry-point discovery).
Exit codes: 0 ok, 1 validation errors, 2 usage or runtime error (`error: …` on stderr).

Environment variables are the Python ones: `UMBRA_FIXED_NOW`, `<judge.api_key_env>`, `OPENAI_API_KEY`,
`AZURE_STORAGE_CONNECTION_STRING` / `UMBRA_STORAGE_ACCOUNT`, `UMBRA_SCOREBOARD_TEMPLATE`, `UMBRA_LOGO`,
`UMBRA_RESULTS_SCHEMA`, `NO_COLOR`. The template, logo and schema are found by walking up from the config's repo
root, the working directory and the application directory.

## Judges

`mock` (deterministic heuristic, SPEC §7), `foundry`, `azure` and `openai` (chat completions over `HttpClient`,
retries on 429/5xx/transport errors honouring `Retry-After`, `<out>/judge-cache.jsonl` shared format with Python).
Keyless foundry/azure auth runs `az account get-access-token --resource https://cognitiveservices.azure.com`
(cached 45 min), exactly like the Python judge; no Azure SDK is needed in the core.

## Custom metric plugins

```csharp
public interface IUmbraMetric { string Id { get; } IDictionary<string, object?> Compute(MetricContext ctx); }
```

Register with `--plugin path/to/Assembly.dll:Namespace.Type` (repeatable) or list the same spec in the rubric's
`plugins:`. Assemblies load in their own `AssemblyLoadContext` (dependencies resolved from the plugin's
`.deps.json`/folder) while `Umbra.Evaluator` is shared with the host. `AssemblyName:Namespace.Type` loads an
assembly already resolvable by the host. Doubles are rounded to 4 places, other non-scalars are stringified, an
exception becomes `{"error": "<Type>: <message>"}`; results land in `cells.metrics.custom.<Id>`.

```bash
dotnet build examples/WordCountMetric -c Release
dotnet run --project src/Umbra.Evaluator.Cli -- run ... \
  --plugin examples/WordCountMetric/bin/Release/net8.0/WordCountMetric.dll:Umbra.Examples.WordCountMetric
```

Python `.py` plugin specs are rejected with a clear error.

## Parity

* `tests/Umbra.Evaluator.Tests/golden/` holds the emulator dry-run captures (`seed 42`, `repeat 2`), the Python
  `results.json` (= `docs/sample-results.json`), `results.csv` and `scoreboard.html` (= `docs/sample-scoreboard.html`)
  produced by the command above; `GoldenTests` re-runs the engine and compares bytes (the `tool` object normalised).
* `golden/yaml/*.json` are PyYAML `safe_load` results of the shipped YAML files; `MiniYaml` must reproduce them.
* Canonical JSON (§2.5), `fmt` (§2.3) and rounding (§2.1, via `decimal` from the `"R"` string) are hand-written;
  `System.Text.Json` is only used to parse (`JsonDocument`, key order preserved, duplicate keys: last wins).
* Lengths, truncation and slicing count code points; lower-casing is ASCII-only; regexes use explicit ASCII classes
  with `RegexOptions.CultureInvariant`; strings sort by code point.

Known differences (outside the byte-identity contract): `cosmos://` input is not implemented in .NET (export to JSON
Lines); YAML anchors/aliases/tags and multi-line quoted scalars are not supported by `MiniYaml`; YAML timestamps stay
strings (identical for plain dates); the console table uses the same layout but is informative only.
