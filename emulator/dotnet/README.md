# UMBRA emulator (.NET 8)

Port of the Python reference emulator ([`../python`](../python)). It has the same three commands, the same flags,
defaults, console output and error messages. It has no NuGet dependencies: YAML uses a port of `yamlmini.py`, and
JSON uses `System.Text.Json` (`JsonDocument`) for parsing plus a hand-written canonical writer.

```
emulator/dotnet/
├── Umbra.Emulator.sln
├── src/Umbra.Emulator/            # console app, AssemblyName umbra-emulator (net8.0, InvariantGlobalization)
├── tests/Umbra.Emulator.Tests/    # xunit; golden/captures-seed42-r2.jsonl = Python dry-run --seed 42 --repeat 2
└── tools/csharp_lint.py           # stdlib structural lint (braces, strings, namespaces, duplicate types)
```

## Build, run, test

Run these from the repository root:

```bash
dotnet build emulator/dotnet/Umbra.Emulator.sln -c Release
dotnet test  emulator/dotnet/Umbra.Emulator.sln

EMU="dotnet emulator/dotnet/src/Umbra.Emulator/bin/Release/net8.0/umbra-emulator.dll"

# 1. replay a dataset through APIM (or production directly with --direct and a keyless `az` token)
UMBRA_API_KEY=<apim-subscription-key> $EMU run --config config/umbra.config.yaml \
    --dataset datasets/contoso-customer-support/cases.jsonl \
    --endpoint https://apim-contoso.azure-api.net/umbra/openai --concurrency 4 --repeat 2 --jitter-ms 0-800 --ui

# 2. fully offline, deterministic dry-run (same bytes as the Python emulator)
$EMU dry-run --config config/umbra.config.yaml --dataset datasets/contoso-customer-support/cases.jsonl \
    --out captures/dry-run/captures.jsonl --seed 42 --repeat 2

# 3. CSV / chat-log JSONL -> UMBRA dataset JSONL
$EMU convert my-prompts.csv my-dataset.jsonl

python3 emulator/dotnet/tools/csharp_lint.py      # structural lint, needs no SDK
```

The flag reference is in the [Python README](../python/README.md). In short:

* `run`: `--config --dataset --endpoint --api-key-env (default UMBRA_API_KEY) --direct --concurrency --rate --repeat
  --jitter-ms --limit --token-limit-param --api-version --timeout --out --ui --port`.
* `dry-run`: `--config --dataset --out --seed --repeat --limit --ui --port`.
* `convert`: `input output`.

Options can be shortened to any unique prefix, as with Python argparse. For example, `--api-key` means
`--api-key-env`.

`--direct` gets its token by running `az account get-access-token --resource https://cognitiveservices.azure.com
--query accessToken -o tsv`. `--ui` serves the same HTML page as `ui.py` on `http://127.0.0.1:<port>/`, along with
`/status` JSON, through `HttpListener`.

## Parity guarantee

For the same config, dataset, `--seed`, `--repeat` and `--limit`, `dry-run` writes a file that is **byte-identical**
to the Python emulator's output (SPEC §14). The golden test enforces this, and these rules make it hold:

* PRNG: `U = SHA-256("<seed>|<model>|<key>|<rep>|<purpose>")[0..8]` (big-endian) / 2^64. The integer-to-double
  conversion is correctly rounded, as in Python.
* Records are compact JSON, and object keys are sorted by **code point**. Floats use the shortest round-trip
  digits (`"R"`) in plain notation, with no exponent and no trailing `.0`. Strings are escaped as in SPEC §2.4, and
  non-ASCII characters are written raw.
* `round1` is `Decimal(repr(x)).quantize(0.1, ROUND_HALF_UP)`. It is computed on the shortest decimal digits.
  `f"{x:.nf}"` and the built-in `round` use the exact binary value with round-half-even.
* Lengths, truncation and token estimates count Unicode code points. Lower-casing is ASCII-only. Regexes use
  explicit ASCII classes. Python `strip()` / `splitlines()` whitespace and line-break sets are reproduced.
* The dataset key order is preserved for `drop_field`, `wrong_value` and `wrong_argument`. Duplicate keys use the
  last value at the first key's position, as in Python `dict`. Integers stay integers (arbitrary precision), and
  numbers containing `.`/`e`/`E` become doubles.

To regenerate the golden file, run this from `emulator/python`:

```bash
PYTHONPATH=src python3 -m umbra_emulator dry-run --config ../../config/umbra.config.yaml \
    --dataset ../../datasets/contoso-customer-support/cases.jsonl \
    --out ../dotnet/tests/Umbra.Emulator.Tests/golden/captures-seed42-r2.jsonl --seed 42 --repeat 2
```

`tests/Umbra.Emulator.Tests/PythonSamples.cs` holds reference values that were generated with Python 3.12 from the
reference implementation: float `repr`/`compact`/rounding/fixed formatting, the SHA-256 units, the MT19937 jitter,
JSON writers, CSV parsing, conversion and YAML.

## Known differences

* The Python emulator uses PyYAML when it is installed and falls back to `yamlmini` otherwise. The .NET emulator
  always uses the `yamlmini` port. Both readers give the same result for `config/umbra.config.yaml`. Exotic YAML
  (anchors, multi-line scalars, dates) is out of scope.
* Python `json` accepts `NaN`/`Infinity` literals and lone-surrogate escapes in datasets, but `System.Text.Json`
  rejects them.
* Live `run` output (timestamps, UUIDs, latencies) is nondeterministic in both implementations. Error strings for
  network failures are approximations of the `urllib` messages.
