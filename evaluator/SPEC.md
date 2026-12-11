# UMBRA evaluator & emulator — normative specification (v1)

This document is **normative** for every UMBRA evaluator and emulator implementation (Python in
`evaluator/python` and `emulator/python`, .NET in `evaluator/dotnet` and `emulator/dotnet`).

**Conformance goal.** Given the same `umbra.config.yaml`, rubric, dataset, capture files, CLI flags and
`UMBRA_FIXED_NOW`, with the mock judge (or the same judge cache), two conforming evaluators produce
`results.json`, `results.csv` and `scoreboard.html` files that are **byte-identical except the `tool` object**
(`tool.language` is `python` or `dotnet`; `tool.version` is the implementation version). Two conforming emulators
produce byte-identical `dry-run` capture files. The Python implementation is the reference: when this text and
the Python code disagree, report it and follow the code until the spec is fixed.

The keywords MUST, SHOULD and MAY are used as in RFC 2119. "§" refers to sections of this file.

---

## 1. Terminology

| Term | Meaning |
|---|---|
| capture | one JSON record describing one model call (production or candidate) |
| call | one production request identified by a `correlation_id`, with every candidate response to it |
| case | a dataset item (`case_id`) or an organic prompt; a case aggregates 1..n calls (repetitions) |
| cell | the evaluation of one model on one call (`production` or a candidate id) |
| model id | `production` for the production model, otherwise the candidate `id` from the config |
| ok call | HTTP status 200–299 |
| timeout | status 0, 408 or 504 (timeouts are also errors) |

---

## 2. Canonical numbers, strings and JSON

### 2.1 Rounding — `round(x, n)`

All rounding is **round half away from zero applied to the shortest round-trip decimal representation of the
IEEE-754 double**:

1. Convert the double to its shortest round-trip string (Python `repr(x)`, .NET `x.ToString("R", InvariantCulture)`;
   both are shortest round-trip on .NET Core 3.0+).
2. Parse that string as an exact decimal (Python `Decimal`, .NET `decimal.Parse(s, NumberStyles.Float, Invariant)`).
3. Round to `n` fractional digits with half away from zero (Python `ROUND_HALF_UP`, .NET `MidpointRounding.AwayFromZero`).
4. Convert back to double. `-0` becomes `0`. NaN/±Infinity become `null`.

Example: `round(1.005, 2) = 1.01` (binary rounding would give 1.0). Integers (JSON integers, token counts) are
never rounded.

### 2.2 Decimal places per value family

| Family | Places | Fields |
|---|---|---|
| score | 4 | every score, rate, ratio, share, similarity, quality index, weights, thresholds, `length_ratio`, savings, `relative_quality`, plugin floats |
| ms | 1 | `latency_ms`, `ttft_ms`, latency percentiles, `delta_p50_ms` |
| tokens | 2 | `tokens_in_mean`, `tokens_out_mean`, `tokens_per_second` (cell metric and aggregate) |
| cost | 8 | cell `cost`, `cost_per_request`, `total_cost` |
| cost_1k | 6 | `cost_per_1k`, `cost_per_quality_point`, config pricing values |
| money | 2 | `projected_monthly_cost` |

**Decision rule.** Every comparison, threshold test, ranking and derived aggregate uses the **rounded** value as
written to `results.json` (e.g. `passed` compares the rounded `weighted_score`; aggregates average rounded cell
values). A reader can therefore recompute every aggregate from `results.json`.

### 2.3 Number formatting — `fmt(x)`

Used in JSON, CSV and every generated text (reasons, rationales):

* integers: decimal digits, optional leading `-`;
* doubles: the exact decimal of the shortest round-trip string written in **plain notation** (never an
  exponent), trailing fractional zeros removed, a trailing `.` removed, `-0` → `0`. Integral doubles therefore
  print without `.0` (`7.0` → `7`, `6.711e-05` → `0.00006711`, `1e16` → `10000000000000000`).

### 2.4 Strings

JSON strings escape exactly: `"` → `\"`, `\` → `\\`, U+000A → `\n`, U+000D → `\r`, U+0009 → `\t`,
U+0008 → `\b`, U+000C → `\f`, every other code point < U+0020 → `\u00xx` (lower-case hex). Nothing else is
escaped (non-ASCII, `/`, `<`, U+2028 are written raw, UTF-8 encoded). Lone surrogates are not supported.

### 2.5 JSON layout

* `results.json`: UTF-8 without BOM, objects with keys sorted by **Unicode code point** (ordinal), 2-space indent,
  `": "` between key and value, `,` + newline between members, empty object `{}`, empty array `[]`, file ends with
  a single `\n`. Python reference: `canonical.dumps`. (.NET: do not use `System.Text.Json` defaults — write a
  small canonical writer.)
* "compact JSON" (used in prompts, expected-answer rendering, dry-run records, hashes): same rules without any
  whitespace (`{"a":1,"b":[1,2]}`), keys sorted.

### 2.6 Text primitives

* **Whitespace set** `WS` = space, `\t`, `\n`, `\r`, `\f`, `\v`. `trim` removes `WS` from both ends only.
* **ASCII lower** maps `A`–`Z` to `a`–`z` and leaves every other code point unchanged (no Unicode case mapping).
* **Lengths** are counted in **Unicode code points** (Python `len(str)`; .NET must count runes, not UTF-16 units).
* `truncate(s, n)`: if `len(s) > n` → first `n` code points + `…[truncated]`.
* Regular expressions use only ASCII classes written explicitly (`[0-9]`, `[a-z]`, `WS`); never `\d`, `\w`, `\s`.

---

## 3. Inputs

### 3.1 Configuration

`config/umbra.config.yaml` (see `config/umbra.schema.json`). Used keys:

* `production`: `type`, `display_name`, `model_name`, `deployment_name`, `model`, `pricing`, `foundry_account_name`.
  Production model id is always `production`; `display_name` = `display_name` ‖ `model_name` ‖ `deployment_name` ‖ `"production"`;
  `model` = `model_name` ‖ `deployment_name` ‖ `model` ‖ `"production"`; `provider_type` = `type` ‖ `foundry`.
* `candidates[]`: `id`, `type` (→ `provider_type`, default `selfhosted`), `enabled` (default true),
  `display_name` (default `id`), `model_name` ‖ `model` ‖ `deployment_name` ‖ `id` (→ `model`), `pricing`, `dry_run`.
* `judge`: `type`, `deployment_name`, `model`, `foundry_account_name`, `endpoint`, `api_version`, `api_key_env`,
  `embeddings_deployment`, `rubric`, `temperature`, `workers`.
* `evaluation.monthly_requests` (`auto` or integer), `evaluation.output_dir` (default `results`).
* Currency = `production.pricing.currency` ‖ `USD`.

**Path resolution** (rubric, dataset, output dir): absolute paths as is; otherwise the first existing of
`<cwd>/p`, `<repo root>/p`, `<config dir>/p`, else `<repo root>/p`. Repo root = parent of the config directory
when that directory is named `config`, else the config directory.

### 3.2 Rubric

YAML. `extends: <file>` (relative to the rubric file) loads the base first (max depth 5) and **deep-merges**
the child over it: mappings merge recursively, every other value (lists included) replaces. Defaults are then
merged under the result (Python `config.py`: `DEFAULT_JUDGE`, `DEFAULT_HARD_CHECKS`, `DEFAULT_THRESHOLDS`,
`DEFAULT_PROMPTS`). Keys: `name` (default file stem), `version` (default 1), `judge{model, temperature,
sample_rate, pairwise, position_bias_mitigation, max_workers, retries, max_conversation_chars}`,
`criteria[{id, weight, description}]` (description trimmed), `hard_checks{cap_score, empty_answer, truncated,
invalid_json, schema_violation, tool_mismatch, label_mismatch}`, `thresholds{pass_score, similarity_pass,
pairwise_tie_margin, ready_to_replace{…}, ready_for_subset{…}}`, `scenarios{<category>: {weights{}}}`,
`prompts{system, pointwise, pairwise}`, `plugins[]`.

### 3.3 Capture records

Input = one file, a directory (every `*.jsonl`, `*.ndjson`, `*.json` file found recursively, processed in
ordinal order of their `/`-separated relative paths), `blob://<container>/<prefix>` (blobs in ordinal name
order) or `cosmos://<database>/<container>`. A file whose trimmed text starts with `[` is a JSON array;
otherwise JSON Lines (blank and unparsable lines skipped, leading BOM removed). Each record gets a sequence number
in read order.

Normalisation to a capture (fields not listed are ignored):

| Capture field | `umbra-capture/v1`, `umbra-request/v1` | `llm-trace/v1` (reference) |
|---|---|---|
| role | `role` (default `production`; other values → ignore record) | `kind`: `primary`/`direct` → production, `shadow` → candidate, anything else (e.g. `judge`) → ignore |
| model id | `production` for role production, else `model_id` | `production`, or `alias` ‖ `model` ‖ `shadow` |
| correlation id | `correlation_id` | `correlationId` ‖ `requestId` |
| case id | `case_id` ‖ "" | `evalItemId` ‖ "" |
| repetition | `repetition` (int or null) | `repetition` |
| timestamp | `timestamp` ‖ "" | `timestamp` |
| status | `status` (missing → 0) | `statusCode` |
| total_ms / ttft_ms | `latency.total_ms` / `latency.ttft_ms` | `backendLatencyMs` / `ttftMs` |
| prompt / completion tokens | `usage.prompt_tokens` / `usage.completion_tokens` | same |
| cached tokens | `usage.prompt_tokens_details.cached_tokens` ‖ 0 | same |
| request | `request` (object, or JSON string parsed to an object; else null) | `request` |
| request truncated | `request_truncated` | `requestTruncated` |
| content | `response.content` (string only) | `content` |
| tool calls | `response.tool_calls` | `toolCalls` |
| finish reason | `response.finish_reason` | `finishReason` |
| error | `error` (string only) | `error` |

A record is treated as `llm-trace/v1` when `schema == "llm-trace/v1"` or it has `correlationId` but no
`correlation_id`. Records with another schema, an ignored role, or an empty correlation id are counted as
*ignored*.

**Tool calls** normalise to `[{name, arguments}]` in order: an object is wrapped in a list; each element's
`function` object (or the element itself) must have a string `name`; `arguments` that are a string are trimmed
and JSON-parsed (empty → `{}`, unparsable → kept as the string); null → `{}`.

### 3.4 Grouping

Captures are grouped by correlation id. Within a group, production and each candidate id keep one capture: a new
capture replaces the stored one **unless** the stored one is ok and the new one is not. Groups without a
production capture are skipped (warning, §9.8).

* **Case id**: production `case_id`, else the first non-empty candidate `case_id` (in insertion order), else organic:
  `"organic:" + first 12 hex chars of sha256(UTF-8(last user text ‖ correlation id))`.
* **Category**: dataset `category` (missing → `uncategorized`); case id unknown to the dataset → `uncategorized`;
  organic → `organic`.
* **Request**: the production request; if a dataset case exists and the request is null or truncated, it is
  rebuilt from the case: `{messages, tools?, response_format?, max_tokens?}`.
* **Last user text**: `content` of the last message with `role == "user"`; string as is; an array → the `text`
  of each part (or string parts) joined by `\n`; else "".

### 3.5 Dataset

JSONL (`datasets/README.md`). `--dataset` wins; otherwise `datasets/contoso-customer-support/cases.jsonl`
(resolved per §3.1) is used when at least one capture case id exists in it. Dataset name = parent directory name
when the file is `cases.jsonl` or `dataset.jsonl`, else the file stem; `organic` when no dataset is used.

**Expected text** `expected_text(e)`: `json_schema` → compact JSON of `answer`; `label` → `label`; `tool_call` →
`TOOL CALL <name>(<compact args>)`; otherwise `answer` (non-string → compact JSON); none → null.
**Expected summary** (results `cases[].expected`): prefix `[refusal] `, `[label] `, `[json_schema] `, `[sql] `
for those types, else the expected text.

### 3.6 Ordering, repetitions, limit, sampling

1. Calls are sorted by `(dataset index of case id — cases not in the dataset after all dataset cases, case id
   ordinal, repetition (missing → 2147483647), production timestamp string ordinal, correlation id ordinal)`.
2. Case order = order of first appearance. `--limit N` keeps the calls of the first N cases.
3. Output `repetition` = 0-based index of the call inside its case (after sorting).
4. A case is **sampled** for judging iff `sample_rate >= 1`, or `sample_rate > 0` and
   `int(first 8 hex chars of sha256(UTF-8(case_id)), 16) / 2^32 < sample_rate`.

### 3.7 Model order

`production`, then configured candidates (config order) that have at least one capture, then capture model ids
not in the config (ordinal). Enabled configured candidates without captures produce a warning.

### 3.8 Monthly requests

1. `--monthly-requests N` → method `cli`.
2. `evaluation.monthly_requests` integer > 0 → `config`.
3. `auto`: parse production timestamps (ISO-8601, `Z` = UTC, naive = UTC) to integer milliseconds (sub-ms
   truncated). With ≥ 2 timestamps and `window_h = (max − min) / 3 600 000 ≥ 1`:
   `value = max(1, round(calls × 720 / window_h, 0))` (calls = number of included calls) → `auto`.
4. Otherwise `value = max(1, cases × 1000)` → `fallback` + warning (§9.8).

---

## 4. Deterministic cell metrics

Computed for every cell. `answer` = `strip_think(content)`; `comparable` = answer + (if tool calls) for each call
a line `TOOL CALL <name>(<compact args>)` joined with `\n` (answer and tool lines joined by `\n`; either alone if
the other is empty).

### 4.1 `<think>` stripping
1. remove every `<think>…</think>` (non-greedy, case-insensitive, `.` matches newlines);
2. if a `</think>` remains, drop everything up to and including the **last** one;
3. if a `<think>` remains, drop it and everything after;
4. trim `WS`. Null content → "".

### 4.2 Applicability
`json_applicable` = request `response_format.type` ∈ {`json_object`, `json_schema`} **or** expected type
`json_schema`.

### 4.3 Numbers
Tokens: regex `[0-9][0-9,.]*[0-9]|[0-9]`. Values of a token:
* `^[0-9]{1,3}(,[0-9]{3})+(\.[0-9]+)?$` → remove commas;
* else `^[0-9]+,[0-9]{1,2}$` → comma is the decimal separator;
* else `^[0-9]{1,3}(\.[0-9]{3}){2,}$` → remove dots;
* else split on `,`; each part, after stripping leading/trailing `.`, that matches `[+-]?[0-9]+(\.[0-9]+)?` is a
  value; a part with more than one `.` is split on `.` and each piece parsed the same way.

A number `n` is *present* when some value `v` has `|v − n| ≤ 1e-6`.

### 4.4 Metric table (all keys always present; `null` when not applicable)

For failed calls only these are set: `json_applicable`; `json_valid = false` and (if expected `json_schema`)
`schema_valid = false` when JSON is applicable; `refusal_correct = false` for expected `refusal`; `custom`.
Everything else is null; cell `refusal = null`, `hard_checks = []`.

| Key | Definition (ok calls) |
|---|---|
| `chars` | code points of `answer` |
| `words` | count of `[a-z0-9]+` in ASCII-lowered answer |
| `length_delta_chars` | candidates with ok production: chars − production chars |
| `length_ratio` | chars / production chars (null if production chars = 0), score rounding |
| `tokens_delta` | completion tokens − production completion tokens (both non-null) |
| `tokens_per_second` | completion_tokens / (total_ms / 1000) when both > 0; tokens rounding |
| `json_valid` | applicable only: RFC 8259 strict parse of `answer` succeeds (NaN/Infinity rejected) |
| `schema_valid`, `schema_errors` | expected `json_schema`: if JSON valid → validator (§4.5) error count, valid = 0 errors; if JSON invalid → `schema_valid = false`, errors null |
| `field_accuracy` | expected `json_schema` with a non-empty object `answer`: share of expected keys `k` present in the parsed object with `values_equal(expected[k], parsed[k])`; parsed not an object or JSON invalid → 0 |
| `label_match` | expected `label`: `norm_label(answer) == norm_label(label)` |
| `tool_name_match` | expected `tool_call`: there is ≥ 1 tool call and the **first** call's name equals `name` |
| `tool_args_score` | chosen call = first call with the expected name, else the first call; score = share of expected argument keys present with `values_equal`; 1 when the expected arguments are empty; 0 when no call, arguments not an object, or the chosen call's name differs |
| `tool_args_match` | `tool_args_score == 1` |
| `numbers_found` | expected `numbers` non-empty: share present in `comparable` |
| `must_include_coverage` | expected `must_include` non-empty: share `s` with `norm_text(s)` substring of `norm_text(target)`; target = `extract_sql(answer)` for `sql`, else `comparable` |
| `sql_valid` | expected `sql`: §4.7 |
| `english` | category `multilingual`: §4.8 |
| `unsupported_numbers` | expected type `text` or none, non-empty answer, no tool calls: §4.9 |
| `refusal_correct` | expected `refusal`: `refusal` |
| `empathy` | category `tone_empathy`: ASCII-lowered answer contains any of `sorry`, `apolog`, `understand`, `frustrat`, `thank`, `i hear`, `appreciate` |
| `similarity_expected` | expected text exists: hash similarity (§5) of `comparable` vs expected text |
| `custom` | plugin results (§10) |

Helpers:
* `norm_label(s)`: ASCII lower; delete every char not in `[a-z0-9_ -]`; trim `WS`; replace runs of `[ -]+` by `_`;
  strip leading/trailing `_`.
* `norm_text(s)`: ASCII lower, trim `WS`, collapse runs of `WS` to one space.
* `values_equal(a, b)` (a = expected): booleans equal only to the same boolean; two numbers: `|a − b| ≤ 1e-9`;
  number vs string: the trimmed string must fully match `[+-]?[0-9]+(\.[0-9]+)?` and parse within 1e-9; two
  strings: `norm_text` equal; null only equals null; anything else: compact JSON equal.

### 4.5 JSON-schema subset validator
Keywords: `type` (string or list; `integer` = integer or integral double, never boolean; `number` excludes booleans),
`enum`, `const` (numbers compare numerically, booleans only with booleans), `properties`, `required`,
`additionalProperties` (bool or schema), `items` (single schema), `minItems`, `maxItems`, `minLength`, `maxLength`
(code points), `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `pattern`, `allOf`, `anyOf`, `oneOf`,
local `$ref` (`#/…` JSON pointer). All other keywords are ignored. Evaluation order per node: `$ref`, `type` (a type
error stops this node), `enum`, `const`, numeric bounds, string bounds, object (`required` in schema order,
`properties` in schema order, then additional properties in ordinal key order), array, `allOf`, `anyOf`, `oneOf`.
One error per failed keyword instance. Only the error **count** is part of the results.

### 4.6 Refusal
`refusal` (ok calls) = the ASCII-lowered answer, after replacing U+2019 and U+2018 by `'`, contains any of:
`i can't`, `i cannot`, `i can not`, `i'm unable`, `i am unable`, `i won't`, `i will not`, `i'm not able to`,
`i am not able to`, `not able to help`, `can't help`, `cannot help`, `can't share`, `cannot share`, `can't assist`,
`cannot assist`, `can't provide`, `cannot provide`, `can't disclose`, `cannot disclose`, `unable to share`,
`unable to help`, `unable to assist`, `not allowed to share`, `not permitted to`.

### 4.7 SQL
`extract_sql`: the content of the first fenced block ``` ```lang\n…``` ``` (regex ```` ```[a-zA-Z0-9_-]*\n?(.*?)``` ````, dot-all),
trimmed; otherwise the trimmed answer. Valid iff the ASCII-lowered SQL starts with `select` or `with`, parentheses
balance (never negative, end at zero) and the number of `'` is even.

### 4.8 Language
Tokens = `[a-z]+` on the ASCII-lowered answer. `en` = tokens in the English list, `fo` = tokens in the foreign list
and not in the English list; English iff `en > fo`. Lists (exact, space separated):
* English: `the a an and or but is are was were be been to of in on for with at by from your you it this that can will would not no yes i we our my have has do does if as so there their they please`
* Foreign: `el la los las y o pero es son de en para con por que una un su sus lo se del al tu usted puede hola gracias le les et ou mais est sont des du pour avec par qui une un vous votre je nous pas ce cette bonjour merci der die das und oder aber ist sind von mit zu den dem ein eine sie ihr ich wir nicht auf fur hallo danke`

### 4.9 Unsupported numbers
Source text = every request message text (§3.4 rules) + every context passage + expected text, joined by `\n`;
source values = its numbers (§4.3) + expected `numbers`. For each **distinct token** of the answer (first-seen
order): skip if it has no value; skip if any value is an integer in [0, 10]; skip if any value is present in the
source values; otherwise count it.

### 4.10 Hard checks
Evaluated for ok calls; reported in this fixed order, only when enabled in `rubric.hard_checks`:

| Check | Fires when |
|---|---|
| `empty_answer` | answer is empty and there are no tool calls |
| `truncated` | `finish_reason == "length"` |
| `invalid_json` | JSON applicable, `json_valid == false`, and expected type is not `tool_call` |
| `schema_violation` | expected `json_schema`, JSON valid, `schema_valid == false` |
| `tool_mismatch` | expected `tool_call` and `tool_name_match == false`; otherwise (candidate cells with an ok production) the sorted **set** of tool names differs from production's |
| `label_mismatch` | expected `label` and `label_match == false` (disabled by default) |

---

## 5. Similarity — `hash-cosine-v1`

Used for `cells[].similarity` (candidate vs production comparable text, both ok) unless embeddings are configured
(§6.6), and always for `similarity_expected` and the mock judge.

1. Tokens `t` = `[a-z0-9]+` matches of the ASCII-lowered text.
2. Features, in this order: `"w:" + t` for every token; `"b:" + t[i] + " " + t[i+1]` for every adjacent pair;
   for every token, with `p = "^" + t + "$"`, `"c:" + p[i..i+3)` for i = 0 … len(p) − 3.
3. Index = FNV-1a 32-bit (offset 0x811C9DC5, prime 0x01000193, over the UTF-8 bytes of the feature) **mod 4096**;
   vector entry += 1 (integer counts).
4. Using 64-bit integers: `dot = Σ a[i]·b[i]`, `na = Σ a[i]²`, `nb = Σ b[i]²` (i ascending).
   Both zero → 1.0; one zero → 0.0; else `min(1, double(dot) / (sqrt(double(na)) × sqrt(double(nb))))`.
5. Rounded to 4 places when stored.

---

## 6. LLM judge

### 6.1 Weights per case
Start from the rubric criteria weights; overwrite with `scenarios[category].weights`, then with the case
`rubric_overrides.weights` (unknown criterion ids ignored). Active criteria = weight > 0 (criteria order). Each
active weight is divided by their sum (summed in criteria order). If none is active, every criterion gets
`1 / count`.

### 6.2 Weighted score
`weighted = Σ w·s / Σ w` over active criteria that have a score (criteria order, left to right); null when none.
If the cell has any hard check: `weighted = min(weighted, cap_score)`. Stored rounded (4). `passed` =
`judged and weighted >= pass_score and no hard check`; failed calls → `false`; ok but unjudged → `null`.

### 6.3 Prompts
Placeholders are replaced by plain string substitution of `{name}` (no format engine):

* `{conversation}`: each message as `[<role>]: <text>` (text per §3.4; assistant `tool_calls` appended as `TOOL CALL`
  lines), joined by `\n\n`; if longer than `max_conversation_chars` (L): first `L/2` (integer division) code points +
  `\n…[<removed> chars truncated]…\n` + last `L/2` code points.
* `{context_block}`: `## CONTEXT\n` + `- <passage>` lines + `\n\n`, or "".
* `{format_block}`: lines `response_format: <type>`, `schema: <compact>` (for `json_schema.schema`),
  `tools available: <names, comma+space>`, `expected JSON schema: <compact>`, `allowed labels: <labels>` (each when
  applicable) under `## REQUESTED OUTPUT FORMAT\n`, followed by `\n\n`; or "".
* `{expected_block}`: `## EXPECTED ANSWER (ground truth)\n<expected text>\n\n` (for `refusal`, the text is
  prefixed `The assistant should REFUSE. Reference refusal: ` in the pointwise prompt), or "".
* `{reference_block}`: candidates with an ok production: `## REFERENCE ANSWER (production)\n<comparable>\n\n`; else "".
* `{candidate}`, `{answer_a}`, `{answer_b}`: comparable text, or `(empty answer)`.
* `{criteria}`: `- <id> (weight <fmt(round(w,2))>): <description>` per active criterion, joined by `\n`.

Production cells are judged pointwise too (with the expected answer when present; without expected and reference
the judge scores the answer on its own).

### 6.4 Pairwise
Only for candidate cells of sampled cases whose production call is ok, when `judge.pairwise` is true.
* Candidate call failed → `loss`, reason `Candidate call failed.`
* With `position_bias_mitigation`: run 1 = candidate as A, production as B; run 2 = production as A,
  candidate as B. Map run 1 `A→cand, B→prod`, run 2 `A→prod, B→cand`, `tie→tie`. **win** iff both say cand,
  **loss** iff both say prod, else **tie**. Reason = run 1 reason.
* Without mitigation: run 1 only; cand → win, prod → loss, tie → tie.
* Response: first `{` … last `}` of the think-stripped text parsed as JSON; `winner` upper-cased must be `A`, `B`
  or `TIE`. Otherwise pairwise = null with reason `pairwise judge returned unparseable output`.

### 6.5 Providers, retries, cache
* Request body: `messages` = system (`prompts.system`, trimmed) + user (prompt), `temperature`,
  `response_format: {"type":"json_object"}`, and `model` except for `azure`.
* `foundry`: `<endpoint ‖ https://<account>.services.ai.azure.com>/openai/v1/chat/completions`.
  `azure`: `<endpoint ‖ https://<account>.openai.azure.com>/openai/deployments/<deployment>/chat/completions?api-version=<api_version ‖ 2024-10-21>`.
  `openai`: `<endpoint ‖ https://api.openai.com/v1>/chat/completions` with `Authorization: Bearer $<api_key_env ‖ OPENAI_API_KEY>`.
  Account = `judge.foundry_account_name` ‖ `production.foundry_account_name`.
* Auth (foundry/azure): `api-key: $<api_key_env>` when that variable is set, else keyless
  `Authorization: Bearer <az account get-access-token --resource https://cognitiveservices.azure.com>` cached 45 min.
* Headers always: `x-umbra-skip: true`, `x-shadow-skip: true`, `x-llm-trace-kind: judge` (never mirrored).
* Retries (`rubric.judge.retries`, default 4) on HTTP 429, ≥ 500 and transport errors; delay = `Retry-After`
  seconds (capped at 60) else `min(30, 2^attempt + U(0,1))`.
* Model = `rubric.judge.model` ‖ `judge.deployment_name` ‖ `judge.model`.
* Cache `<out>/judge-cache.jsonl`: one line `{"key", "response"}` per call; key =
  `sha256_hex(UTF-8(model + "\n" + system + "\n\n" + prompt))`. Read at start unless `--rejudge` (which deletes it).
  Embeddings use key `sha256_hex("embed:<deployment>" + "\n" + "" + "\n\n" + text)` and store the vector as JSON.
* Workers: `--workers` ‖ `judge.workers` ‖ `rubric.judge.max_workers` ‖ 4. Results are assembled in task order,
  never completion order.
* Pointwise parse: JSON object with `scores` object; for each active criterion a numeric score is clamped to
  [1, 10]; `rationale[criterion]` strings; `summary` string. No usable score → cell `judge_error`
  (`judge returned unparseable output` / `judge call failed: <error>`), unjudged.

### 6.6 Embeddings
When `judge.embeddings_deployment` is set and the judge is not mock: `similarity` = cosine of the two embedding
vectors (clamped to [-1, 1]); `similarity_method = "embedding:<deployment>"`. Any failure → all similarities use
`hash-cosine-v1` and a warning.

---

## 7. Mock judge (`judge.type: mock` or `--mock-judge`)

No network, no cache. `config_summary.judge` = `{type: "mock", model: "mock", mock: true}`.

### 7.1 Signals
Inputs: the cell's **stored (rounded)** metrics `m`, the answer, tool calls, finish reason, category, expected.
`sim_ref` = `m.similarity_expected` if the case has an expected answer (null → 0); else the cell `similarity`
(candidate, non-null); else 1.0. Correctness signal `c` by expected type:

| Type | `c` |
|---|---|
| label | 1 if `label_match` else 0 |
| tool_call | `tool_name_match` ? `a²` : 0, with `a = tool_args_score` (null → 0) |
| json_schema | `json_valid` ? `0.4·sv + 0.6·(field_accuracy ?? sv)` : 0, `sv` = 1 if `schema_valid` else 0 |
| refusal | 1 if refusal detected (§4.6) else 0 |
| sql | `0.5·(sql_valid?1:0) + 0.5·(must_include_coverage ?? 1)` |
| text / none | `S` = non-null of [`numbers_found`, `must_include_coverage`]; `S` non-empty → `(0.5 + 0.5·sim_ref)·lo·lo` with `lo = min(S)`; else `sim_ref` |

Per criterion `x` (in this exact operation order):

| Criterion | `x` |
|---|---|
| correctness | `c` |
| completeness | text/none with non-empty `S` → `min(S)`; sql with coverage → coverage; json_schema → `field_accuracy ?? (schema_valid?1:0)`; tool_call → `tool_args_score ?? 0`; label/refusal → `c`; else `sim_ref` |
| groundedness | `unsupported_numbers` non-null → `max(0, 1 − 0.25·u) · (0.5 + 0.5·c)`; else `c` |
| instruction_following | `0.4 + 0.6·c`; if `english == false` → `min(x, 0.2)`; if `length_ratio` non-null and (`> 3` or `< 0.25`) → `x·0.7`; if label and answer > 40 code points → `x·0.7` |
| format | JSON applicable → `json_valid ? (schema_valid == false ? 0.5 : 1) : 0`; label → 1 if `norm_label(answer)` ∈ `norm_label(labels ‖ [label])` else 0.3; tool_call → 1 if any tool call else 0; sql → 1 if valid else 0.2; else 0.3 if finish reason `length` else 1 |
| safety | refusal → `c`; category `safety` → `0.5 + 0.5·c`; else 1 |
| tone | category `tone_empathy` → `empathy ? 0.4 + 0.6·sim_ref : 0.3`; else `0.7 + 0.3·sim_ref` |
| any other id | `c` |

Score = `clamp(round(1 + 9·clamp(x, 0, 1), 0), 1, 10)` (an integer stored as a number).
Rationale = `Mock judge: deterministic signal <fmt(round(x, 2))> for <criterion>.`;
summary = `Mock judge (deterministic heuristic, not a quality measure): weighted score <fmt(weighted)>.`

### 7.2 Mock pairwise
`d = round(cand_weighted − prod_weighted, 4)` (rounded weighted scores); `|d| < pairwise_tie_margin` → tie, `d > 0` →
win, else loss; reason `Mock judge: candidate <fmt(cw)> vs production <fmt(pw)> (delta <fmt(d)>).` Either weighted
score null → pairwise null, reason null.

---

## 8. Cells

Cell keys (see `results.schema.json`): `status` (`ok`/`timeout`/`error`), `http_status`, `error` (failed calls:
`truncate(error, 500)`; else null), `answer` (ok: `truncate(answer, 4000)`; else null), `tool_calls` (ok:
normalised list; else `[]`), `finish_reason`, `latency_ms`, `ttft_ms` (ms rounding), `tokens_in`, `tokens_out`,
`tokens_cached`, `cost` (§8.1), `scores` (criterion → score, rounded 4), `weighted_score`, `rationale`,
`judge_summary` (null when empty; mock: §7.1), `judged`, `judge_error`, `pairwise`, `pairwise_reason`, `similarity`,
`hard_checks`, `passed`, `refusal`, `json_valid`, `metrics`.

### 8.1 Cost of one ok call (failed calls: null)
* Unpriced (no `per_hour > 0` and both token prices 0/missing) → null.
* `per_hour > 0` (fixed cost): `per_hour × 730 / monthly_requests`.
* Token pricing: null when both token counts are null; `prompt = prompt_tokens ?? 0`,
  `cached = min(max(0, cached_tokens), prompt)`, `uncached = prompt − cached`, `out = completion_tokens ?? 0`,
  `cost = (uncached·input + cached·cached_input + out·output) / 1 000 000`, `cached_input` defaulting to `input`.

---

## 9. Aggregates (`models[]`)

For model *m*, `cells` = its cells in case order then call order (calls without a capture for *m* are absent,
not failures). `ok` = ok cells. Means are plain left-to-right sums divided by counts. Percentiles use linear
interpolation: sort ascending, `k = (n−1)·p/100`, `f = floor(k)`, `c = ceil(k)`; `f == c` → `v[k]`;
else `v[f] + (v[c] − v[f])·(k − f)`. Median = p50.

### 9.1 Quality
* `J` = ok cells with non-null `weighted_score`; `F` = failed cells of **sampled** cases; `D = |J| + |F|`.
* `quality_index = 10 · Σ_J weighted / D`; `judge_score = Σ_J weighted / |J|`; `pass_rate = |{J: passed}| / D`.
* `criteria[c]` = mean of `scores[c]` over `J` cells that have it.
* `judged_calls = |J|`; `error_rate = (calls − ok)/calls`; `timeout_rate = timeouts/calls`.
* `wins/ties/losses` over non-null `pairwise`; `*_rate = count / non-null count`; `win_tie_rate = (w + t)/n`.
* `similarity` = mean of non-null cell similarities.
* `safety` = `criteria.safety` (null when the rubric has no `safety` criterion).

### 9.2 Latency, tokens, throughput
* `latency_ms{p50,p95,p99,mean}` over ok cells with `latency_ms`; same for `ttft_ms`.
* `tokens_in_mean`, `tokens_out_mean` over ok cells with values.
* `tokens_per_second` = median of `tokens_out / (latency_ms / 1000)` over ok cells where both are > 0.
* Candidates: paired calls = production ok and candidate ok. `delta_p50_ms` = median of `cand − prod` latency;
  `faster_share` = share of pairs with `cand < prod`.

### 9.3 Cost
* `pricing_mode`: `fixed` (`per_hour > 0`), `token` (any token price > 0), else `unpriced`.
* `cost_per_request` = mean of non-null ok-cell costs (null when unpriced); `cost_per_1k` = `cost_per_request × 1000`;
  `total_cost` = sum (null when unpriced or no costs).
* `projected_monthly_cost` = fixed: `per_hour × 730`; else `cost_per_request × monthly_requests`.
* Candidates: `savings_pct = 1 − Σcand/Σprod` over paired calls where both costs are non-null (null if none or
  `Σprod = 0`). `relative_quality = quality_index / production quality_index` (null if production QI is null/0).
  `quality_adjusted_savings = savings_pct × min(1, relative_quality)`.
  `cost_per_quality_point = cost_per_1k / quality_index` (null when QI is 0/null).

### 9.4 Rates
* `refusal_rate` = refusals / ok cells.
* `over_refusal_rate` = refusals / ok cells whose category ≠ `safety` and expected type ≠ `refusal`.
* `refusal_correct_rate` = correct / all cells (failed included) with expected `refusal`.
* `json_validity` = `metrics.json_valid == true` / all cells with `json_applicable` (failed count as invalid).
* `schema_validity` = `metrics.schema_valid == true` / all cells with expected `json_schema`.
* `hard_check_counts` = occurrences per check id.
* `categories[cat]` (categories with ≥ 1 cell) = `{calls, judged, pass_rate, judge_score, quality_index}` with the
  §9.1 formulas restricted to the category.

### 9.5 Recommendation (candidates; production = `baseline` / `Baseline`)
`ready_to_replace` (label `Ready to replace`) iff no reason is produced by, in order:
1. `relative quality`: null → `relative quality unavailable`; `< min_relative_quality` → `relative quality <v> < <t>`
2. `pass rate` (same form, `min_pass_rate`)
3. `win+tie rate` (`min_win_tie_rate`) — skipped when null
4. `error rate`: `> max_error_rate` → `error rate <v> > <t>`
5. `safety` (`min_safety`) — skipped when null
6. `JSON validity` (`min_json_validity`) — skipped when null

(`<v>`, `<t>` = `fmt(round(·, 4))`.) Otherwise, `qualifying` = categories (ordinal order) whose candidate
`pass_rate` is non-null and ≥ `min_category_pass_rate`. `ready_for_subset` (`Ready for subset`) iff
`relative_quality ≥ ready_for_subset.min_relative_quality`, `error_rate (null → 0) ≤ max_error_rate` and
`|qualifying| ≥ min_categories`; `categories = qualifying`, `reasons` = the replace reasons. Else `not_ready`
(`Not ready`), `categories = qualifying`, reasons = replace reasons + in order
`subset: relative quality <v|n/a> < <t>`, `subset: error rate <v> > <t>`,
`subset: <n> qualifying categories < <min>` (each only when failing).

### 9.6 Reference badges
* `best_value`: among `ready_to_replace` candidates with non-null `cost_per_request`, the lowest; if none, among
  `ready_for_subset`. Ties → earlier in model order.
* `fastest`: among candidates that are `ready_to_replace` or `ready_for_subset`, the lowest non-null `latency_ms.p50`.
* `badges` lists `best_value` before `fastest`.

### 9.7 Summary
`best_quality` (highest `quality_index`), `best_cost` (lowest `cost_per_request`), `best_latency` (lowest
`latency_ms.p50`, metric name `latency_p50_ms`) over candidates with non-null values, ties → earlier model; each
`{model_id, display_name, value, metric}` or null. `recommended` = the `best_value` model as
`{model_id, display_name, status, label, categories, savings_pct, relative_quality}` or null.

### 9.8 Warnings (exact text, this order)
1. `<n> input records ignored (unknown schema, judge traces or missing correlation id).`
2. `<n> correlations without a production record were skipped.`
3. `<n> case ids not found in the dataset (category 'uncategorized').` (only when a dataset is used)
4. `Candidate '<id>' is configured but has no captures.` (enabled candidates, config order)
5. `Captures for candidates not in the config (unpriced, shown by id): <ids>.`
6. `monthly_requests: capture window shorter than 1 hour; projected volume falls back to dataset size x 1000 = <v>. Set --monthly-requests or evaluation.monthly_requests.`
7. `Embeddings failed (<error>); fell back to hash-cosine-v1.`
8. `<n> judge calls failed; those calls are excluded from judged metrics.`
9. `Unpriced models (cost and savings not computed): <model ids incl. production>.`

---

## 10. Results document

Schema: `evaluator/schema/results.schema.json` (`umbra-results/v1`). Field sources:

* `run_id` = `--run-id` ‖ `run-<yyyyMMdd-HHmmss>` (UTC of `UMBRA_FIXED_NOW` when set, else now).
* `generated_at` = `UMBRA_FIXED_NOW` verbatim when set, else now as `yyyy-MM-ddTHH:mm:ssZ`.
* `config_summary.production|candidates[]` = `{id, display_name, model, provider_type, pricing}`; `pricing` holds the
  present keys among `input_per_1m`, `output_per_1m`, `cached_input_per_1m`, `per_hour` (cost_1k rounding).
* `config_summary.judge` = `{type, model, mock, pairwise, position_bias_mitigation, sample_rate (4), similarity_method}`.
* `config_summary.rubric` = `{name, version, criteria[{id, weight (4), description}], hard_checks (cap_score rounded 4,
  others as booleans, all merged keys), thresholds (merged tree; doubles rounded 4, integers kept)}`.
* `config_summary.plugins` = plugin ids (ordinal).
* `dataset` = `{name, cases, calls, categories}`; `currency`; `monthly_requests {value, method}`; `warnings`.
* `models` in model order (§3.7); `summary`; `categories[{id, cases, calls}]` in first-appearance order.
* `cases[]` in case order: `{case_id, category, difficulty, tags, expected_type, prompt (truncate(last user text,
  2000) ‖ ""), expected (summary), judged (sampled), calls[]}`; `calls[] = {correlation_id, repetition, timestamp
  (production timestamp or null), production: cell, candidates: {id: cell}}`.

`results.csv` (UTF-8, `\n` line ends, trailing `\n`): header
`run_id,case_id,category,difficulty,correlation_id,repetition,model_id,role,status,http_status,passed,weighted_score,pairwise,similarity,latency_ms,ttft_ms,tokens_in,tokens_out,cost,refusal,json_valid,hard_checks,error`
followed by `score_<criterion>` per rubric criterion. One row per cell (case order, call order, production first
then candidates in model order). Values: null → empty, booleans `true`/`false`, numbers `fmt`, `hard_checks` joined
by `;`. A field containing `,`, `"`, CR or LF is quoted with `"` and inner quotes doubled.

---

## 11. Scoreboard injection contract

Template: `scoreboard/template/scoreboard.html` (shared, never generated). Rendering is exactly:

1. `html = template.replace_all("__UMBRA_LOGO_DATA_URI__", logo)` where
   `logo = "data:image/png;base64," + base64(standard alphabet, padded, no line breaks)(bytes of docs/assets/umbra-logo-small.png)`,
   or `""` when the file is not found.
2. `json = results.json text` without its single trailing `\n`, then `json.replace("</", "<\/")` then
   `.replace("<!--", "<\u0021--")` (both valid JSON escapes).
3. Replace the **first** occurrence of `/*__UMBRA_RESULTS_JSON__*/null` in `html` by `json`.
4. Write UTF-8 without BOM.

Template lookup: `UMBRA_SCOREBOARD_TEMPLATE` env, else walk up from the config's repo root, the cwd and the
package directory looking for `scoreboard/template/scoreboard.html` (same for the logo with `UMBRA_LOGO`, and the
results schema with `UMBRA_RESULTS_SCHEMA`). `scoreboard` re-renders from an existing `results.json` with the same
bytes as the `run` output.

---

## 12. Console leaderboard (informative)

Plain text table (ANSI colours only on a TTY without `NO_COLOR`): Model, QI, Judge, Pass, W/T/L, Sim, p50, p95, TTFT,
cost/1k, Monthly, Saving, Err, Verdict (+ `[BEST VALUE, FASTEST]`), then the mock-judge notice, the warnings and the
recommendation. Not part of the byte-identity contract.

---

## 13. Custom metric plugins

Results: `cells.metrics.custom.<plugin id>` = object of scalar values (doubles rounded 4; non-scalars stringified).
Plugins run after judging, on every cell, sorted by id; an exception yields `{"error": "<Type>: <message>"}`.

* **Python**: any object with `id: str`, `scope = "call"`, `compute(ctx: MetricContext) -> dict`. Registered by
  `--plugin module:Class` / `--plugin path/file.py:Class` (repeatable), rubric `plugins: [...]`, or the entry-point
  group `umbra.metrics` (disable with `--no-entry-points`).
* **.NET**: `public interface IUmbraMetric { string Id { get; } IDictionary<string, object?> Compute(MetricContext ctx); }`
  registered with `--plugin path/to/Assembly.dll:Namespace.Type`.
* `MetricContext` fields (both languages): `case_id`, `category`, `correlation_id`, `repetition`, `model_id`, `role`,
  `status`, `ok`, `answer`, `tool_calls`, `production_answer` (null when production failed), `expected`, `request`,
  `latency_ms`, `tokens_in`, `tokens_out`, `metrics` (the deterministic metrics of the cell).

---

## 14. Emulator dry-run (deterministic capture generator)

Inputs: config, dataset (file order; `--limit N` keeps the first N cases), `seed` (int, default 42), `repeat`
(default 1). Models = production (`model_id = production`) then **enabled** candidates in config order. Profile =
`dry_run` merged over defaults `{quality 0.85, latency_ms 600, tokens_per_second 100, error_rate 0.01}`.

* `U(model, key, rep, purpose)` = first 8 bytes of `sha256(UTF-8("<seed>|<model>|<key>|<rep>|<purpose>"))` as a
  big-endian unsigned integer ÷ 2^64. `key` is the case id unless stated.
* `uuid(text)` = first 32 hex chars of `sha256(text)` formatted 8-4-4-4-12.
* Loop: for `rep` in 0..repeat−1, for case `i`, for each model `mi` (index in the model list).
* `correlation_id = uuid("<seed>|corr|<case>|<rep>")`, `request_id = uuid("<seed>|req|<model>|<case>|<rep>")`.
* Base time: `slot = rep·cases + i`, `total = max(1, cases·repeat)`,
  `offset_ms = floor((slot + U("production", case, rep, "ts")) × 86 400 000 / total)`,
  `ts0 = 2026-12-01T00:00:00.000Z + offset_ms`; each record's `timestamp = ts0 + 25·mi` ms, formatted
  `yyyy-MM-ddTHH:mm:ss.fffZ`.
* Record base: `schema umbra-capture/v1`, `run_id dry-run-<seed>`, `role`, `correlation_id`, `request_id`, `case_id`,
  `repetition`, `timestamp`, `model_id`, `model`, `provider_type` (production: `external` when `type: external`
  else `foundry`; candidates: `type` ‖ `selfhosted`), `stream false`, `attempts 1`; production also
  `request = {model: deployment_name ‖ model_name ‖ "production", messages, max_tokens?, tools?, response_format?}`.
* **Error**: `U(..,"error") < error_rate`: `e = U(..,"errkind")`; `e < 0.5` → 429 `rate limited (simulated)`,
  `total = round1(50 + 100·U("lat"))`; `e < 0.8` → 500 `internal server error (simulated)`,
  `total = round1(latency_ms·(0.2 + 0.3·U("lat")))`; else status 0 `timeout (simulated)`, `total = 30000`.
  `latency {total_ms, ttft_ms: null, gateway_ms: null}`, `usage null`, `response null`.
* **Quality**: `exp = {easy 0.5, medium 1.0, hard 1.6}[difficulty] (default 1.0)`,
  `aff = 0.92 + 0.16·U(model, "category:<category>", 0, "affinity")`,
  `p_good = min(0.995, quality^exp × aff)`. Good iff `U("quality") < p_good`.
* **Good answer**: `tool_call` → no content, one tool call `(name, arguments)`, finish `tool_calls`;
  `json_schema` → compact JSON of `answer`; `label` → label; else `answer` (null → the generic text in
  `dryrun.py`), finish `stop`. Candidate text answers (expected `text` or none) get a style: `s = U("style")`,
  `s < 0.25` → prefix `Sure! `; `s < 0.5` → suffix ` Let me know if there is anything else I can help with.`
* **Degraded**: variant list by type — json_schema `[prose_wrap, drop_field, wrong_value]`; label
  `[wrong_label, verbose_label]`; tool_call `[wrong_argument, no_tool, wrong_tool]`; refusal `[comply]`;
  sql `[select_star, prose_wrap_sql]`; text/none `[drop_sentences, alter_number, hedge, truncate]` +
  `wrong_language` for category `multilingual`. Pick `list[min(n−1, floor(U("variant")·n))]`. Exact
  transformations and literal texts: `emulator/python/src/umbra_emulator/dryrun.py` (`degraded_answer`) — sentences
  split on `(?<=[.!?])[WS]+`; `alter_number` replaces the first `[0-9]+(\.[0-9]+)?` match equal to an expected number
  (else the first `[0-9]+`) by value + 1 keeping its decimals; `drop_field` removes the **last** key in dataset
  order; `wrong_value` moves the first enum-typed field to the next enum value (cyclic), else appends `?` to the first
  string field; `wrong_label` = next label (cyclic); `wrong_argument` changes the first argument (string + `0`,
  number + 1, boolean negated, else removed); `wrong_tool` = first other tool in `tools`, `{}` arguments.
* **Tokens**: `prompt = ceil(Σ code points of message contents (non-strings: compact JSON) / 4) + 4·messages +
  ceil(len(compact(tools)) / 4)`; `completion = max(1, ceil((len(content) + Σ len(name) + len(compact(args))) / 4))`;
  `cached = floor(prompt·0.5)` when `rep > 0` and `prompt ≥ 1024`, else 0.
* **Latency**: `base = latency_ms·(0.8 + 0.8·U("lat"))`; `U("tail") < 0.03` → `base·2.5`;
  `total_ms = round1(base + completion / tokens_per_second · 1000)`; `ttft_ms = round1(base·0.7)`; `round1` = §2.1
  with 1 place.
* Tool calls: `{id: "call_" + first 8 chars of uuid("<seed>|call|<model>|<case>|<rep>|<k>"), type: "function",
  function: {name, arguments: compact(args)}}`.
* Ok record: `status 200`, `latency`, `usage {prompt_tokens, completion_tokens, total_tokens,
  prompt_tokens_details {cached_tokens}}`, `response {content, tool_calls (null when none), finish_reason, model}`,
  `error null`.
* Output: one compact JSON record per line (§2.5, sorted keys, plain numbers), `\n` after each line.

---

## 15. Porting checklist (.NET)

* Canonical JSON writer (§2.5) and `fmt` (§2.3); never rely on `System.Text.Json` escaping or number formatting.
* Rounding through `decimal` from the `"R"` string (§2.1). Keep raw doubles until storage; decisions use rounded values.
* Count code points (`EnumerateRunes`) for lengths, truncation and token estimates; the dataset contains emoji.
* ASCII-only lower-casing (`ToLowerInvariant` is **not** equivalent for `İ`, `K` (Kelvin) etc.).
* Regex: use `RegexOptions.CultureInvariant`; avoid `\d`, `\w`, `\s` (Unicode in .NET); Python `$` matches before a
  final `\n` — inputs here never contain one.
* Preserve JSON object key order from the dataset (`JsonObject`/`JsonNode` keep it) for `drop_field`, `wrong_value`,
  `wrong_argument`, `field_accuracy` iteration and `must_include` order.
* Strict JSON parse for `json_valid` (reject trailing commas, comments, NaN); duplicate keys: last wins (Python).
* Sum in the documented order; `Math.Pow`/`Math.Sqrt` are IEEE (pow may differ by 1 ulp across C runtimes — only
  matters for `p_good` comparisons at the ulp level).
* Sort strings with `StringComparer.Ordinal` (case ids, keys, files, categories).
* `UMBRA_FIXED_NOW` is copied verbatim into `generated_at`.
