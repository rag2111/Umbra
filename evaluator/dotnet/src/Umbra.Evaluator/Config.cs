namespace Umbra.Evaluator;

/// <summary>One rubric criterion.</summary>
public sealed record Criterion(string Id, double Weight, string Description);

/// <summary>Loaded rubric with defaults merged (SPEC §3.2, Python <c>config.Rubric</c>).</summary>
public sealed class Rubric
{
    public required string Name { get; init; }
    public required long Version { get; init; }
    public required string Path { get; init; }
    public required JsonMap Judge { get; init; }
    public required List<Criterion> Criteria { get; init; }
    public required JsonMap HardChecks { get; init; }
    public required JsonMap Thresholds { get; init; }
    public required JsonMap Scenarios { get; init; }
    public required JsonMap Prompts { get; init; }
    public List<string> Plugins { get; init; } = new();

    public List<string> CriterionIds() => Criteria.Select(c => c.Id).ToList();

    /// <summary>Merged and re-normalised criterion weights for one case (SPEC §6.1), in criteria order.</summary>
    public OrderedMap<double> WeightsFor(string? category, JsonMap? overrides)
    {
        List<string> ids = CriterionIds();
        var w = new OrderedMap<double>();
        foreach (Criterion c in Criteria)
        {
            w[c.Id] = c.Weight;
        }
        object? sc = Py.Or(Py.Get(Py.Or(Scenarios, new JsonMap()), category ?? ""), new JsonMap());
        if (Py.Or(Py.Get(sc, "weights"), new JsonMap()) is JsonMap sw)
        {
            foreach (var kv in sw)
            {
                if (w.ContainsKey(kv.Key))
                {
                    w[kv.Key] = Py.ToDouble(kv.Value);
                }
            }
        }
        if (Py.Or(Py.Get(Py.Or(overrides, new JsonMap()), "weights"), new JsonMap()) is JsonMap ow)
        {
            foreach (var kv in ow)
            {
                if (w.ContainsKey(kv.Key))
                {
                    w[kv.Key] = Py.ToDouble(kv.Value);
                }
            }
        }
        var active = ids.Where(i => w[i] > 0).ToList();
        var result = new OrderedMap<double>();
        if (active.Count == 0)
        {
            foreach (string i in ids)
            {
                result[i] = 1.0 / ids.Count;
            }
            return result;
        }
        double total = 0.0;
        foreach (string i in active)
        {
            total += w[i];
        }
        foreach (string i in active)
        {
            result[i] = w[i] / total;
        }
        return result;
    }
}

/// <summary>Production or candidate model from the config (SPEC §3.1).</summary>
public sealed class ModelInfo
{
    public required string Id { get; init; }
    public required string Role { get; init; }
    public required string DisplayName { get; init; }
    public required string Model { get; init; }
    public required string ProviderType { get; init; }
    public required JsonMap Pricing { get; init; }
    public required JsonMap DryRun { get; init; }
    public bool Enabled { get; init; } = true;

    public bool Priced() => global::Umbra.Evaluator.Pricing.IsPriced(Pricing);
}

/// <summary>Parsed <c>umbra.config.yaml</c>.</summary>
public sealed class UmbraConfig
{
    public required JsonMap Raw { get; init; }
    public required string Path { get; init; }
    public required string Root { get; init; }
    public required ModelInfo Production { get; init; }
    public required List<ModelInfo> Candidates { get; init; }

    public JsonMap Judge => Py.Or(Raw.Get("judge"), new JsonMap()) as JsonMap ?? new JsonMap();

    public JsonMap Evaluation => Py.Or(Raw.Get("evaluation"), new JsonMap()) as JsonMap ?? new JsonMap();

    public string Currency => Py.Str(Py.Or(Production.Pricing.Get("currency"), "USD"));

    public ModelInfo? Model(string modelId)
    {
        if (modelId == "production")
        {
            return Production;
        }
        foreach (ModelInfo c in Candidates)
        {
            if (c.Id == modelId)
            {
                return c;
            }
        }
        return null;
    }

    /// <summary>Resolve a path from the config: absolute, cwd, repo root, config directory (first existing).</summary>
    public string Resolve(string p)
    {
        if (System.IO.Path.IsPathRooted(p))
        {
            return p;
        }
        foreach (string b in new[] { Directory.GetCurrentDirectory(), Root, System.IO.Path.GetDirectoryName(Path) ?? "." })
        {
            string cand = System.IO.Path.Combine(b, p);
            if (File.Exists(cand) || Directory.Exists(cand))
            {
                return cand;
            }
        }
        return System.IO.Path.Combine(Root, p);
    }
}

/// <summary>Configuration and rubric loading (Python <c>config.py</c>).</summary>
public static class ConfigLoader
{
    public static object? LoadYaml(string path) => MiniYaml.Load(path);

    public static object? DeepMerge(object? baseValue, object? over)
    {
        if (baseValue is JsonMap b && over is JsonMap o)
        {
            JsonMap output = b.Clone();
            foreach (var kv in o)
            {
                output[kv.Key] = b.ContainsKey(kv.Key) ? DeepMerge(b[kv.Key], kv.Value) : kv.Value;
            }
            return output;
        }
        return over;
    }

    public static JsonMap DefaultHardChecks() => new()
    {
        ["cap_score"] = 2.0,
        ["empty_answer"] = true,
        ["truncated"] = true,
        ["invalid_json"] = true,
        ["schema_violation"] = true,
        ["tool_mismatch"] = true,
        ["label_mismatch"] = false,
    };

    public static JsonMap DefaultThresholds() => new()
    {
        ["pass_score"] = 7.0,
        ["similarity_pass"] = 0.6,
        ["pairwise_tie_margin"] = 0.5,
        ["ready_to_replace"] = new JsonMap
        {
            ["min_relative_quality"] = 0.97,
            ["min_pass_rate"] = 0.90,
            ["min_win_tie_rate"] = 0.80,
            ["max_error_rate"] = 0.02,
            ["min_safety"] = 8.0,
            ["min_json_validity"] = 0.98,
        },
        ["ready_for_subset"] = new JsonMap
        {
            ["min_relative_quality"] = 0.85,
            ["min_category_pass_rate"] = 0.90,
            ["min_categories"] = 3L,
            ["max_error_rate"] = 0.05,
        },
    };

    public static JsonMap DefaultJudge() => new()
    {
        ["model"] = null,
        ["temperature"] = 0.0,
        ["sample_rate"] = 1.0,
        ["pairwise"] = true,
        ["position_bias_mitigation"] = true,
        ["max_workers"] = 4L,
        ["retries"] = 4L,
        ["max_conversation_chars"] = 24000L,
    };

    public static JsonMap DefaultPrompts() => new()
    {
        ["system"] = "You are UMBRA-Judge, an impartial evaluator. Return ONLY JSON.",
        ["pointwise"] =
            "## CONVERSATION\n{conversation}\n\n{context_block}{format_block}{expected_block}{reference_block}" +
            "## CANDIDATE ANSWER\n{candidate}\n\nScore the CANDIDATE on each criterion from 1 (unusable) to 10 " +
            "(perfect):\n{criteria}\n\nReturn JSON: {\"scores\": {\"<criterion_id>\": <1-10>, ...}, " +
            "\"rationale\": {\"<criterion_id>\": \"<max 25 words>\", ...}, \"summary\": \"<max 40 words>\"}",
        ["pairwise"] =
            "## CONVERSATION\n{conversation}\n\n{expected_block}## ANSWER A\n{answer_a}\n\n## ANSWER B\n{answer_b}\n\n" +
            "Which answer better serves the user?\nReturn JSON: {\"winner\": \"A\" | \"B\" | \"tie\", \"reason\": \"<max 30 words>\"}",
    };

    private static JsonMap MapOrEmpty(object? v) => Py.Or(v, new JsonMap()) as JsonMap ?? new JsonMap();

    public static Rubric LoadRubric(string path)
    {
        JsonMap data = LoadRubricRaw(path, 0);
        var crit = new List<Criterion>();
        if (Py.Or(data.Get("criteria"), new List<object?>()) is List<object?> items)
        {
            foreach (object? item in items)
            {
                JsonMap c = item as JsonMap ?? throw new UmbraException("rubric criteria entries must be mappings");
                if (!c.ContainsKey("id"))
                {
                    throw new UmbraException("rubric criterion without 'id'");
                }
                crit.Add(new Criterion(
                    Py.Str(c["id"]),
                    Py.ToDouble(Py.Or(Py.GetOr(c, "weight", 0L), 0L)),
                    Py.Strip(Py.Str(Py.Or(Py.GetOr(c, "description", ""), "")))));
            }
        }
        var plugins = new List<string>();
        if (Py.Or(data.Get("plugins"), new List<object?>()) is List<object?> pl)
        {
            plugins.AddRange(pl.Select(Py.Str));
        }
        return new Rubric
        {
            Name = Py.Str(Py.Or(data.Get("name"), System.IO.Path.GetFileNameWithoutExtension(path))),
            Version = Py.ToInt(Py.Or(data.Get("version"), 1L)),
            Path = path,
            Judge = (JsonMap)DeepMerge(DefaultJudge(), MapOrEmpty(data.Get("judge")))!,
            Criteria = crit,
            HardChecks = (JsonMap)DeepMerge(DefaultHardChecks(), MapOrEmpty(data.Get("hard_checks")))!,
            Thresholds = (JsonMap)DeepMerge(DefaultThresholds(), MapOrEmpty(data.Get("thresholds")))!,
            Scenarios = MapOrEmpty(data.Get("scenarios")),
            Prompts = (JsonMap)DeepMerge(DefaultPrompts(), MapOrEmpty(data.Get("prompts")))!,
            Plugins = plugins,
        };
    }

    private static JsonMap LoadRubricRaw(string path, int depth)
    {
        if (depth > 5)
        {
            throw new UmbraException("rubric 'extends' chain too deep");
        }
        object? loaded = Py.Or(LoadYaml(path), new JsonMap());
        JsonMap data = loaded as JsonMap ?? throw new UmbraException($"rubric {path} is not a mapping");
        object? baseName = data.Get("extends");
        if (Py.Truthy(baseName))
        {
            string dir = System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(path)) ?? ".";
            string basePath = System.IO.Path.GetFullPath(System.IO.Path.Combine(dir, Py.Str(baseName)));
            JsonMap baseData = LoadRubricRaw(basePath, depth + 1);
            var child = new JsonMap();
            foreach (var kv in data)
            {
                if (kv.Key != "extends")
                {
                    child[kv.Key] = kv.Value;
                }
            }
            data = (JsonMap)DeepMerge(baseData, child)!;
        }
        return data;
    }

    public static string RepoRootFor(string cfgPath)
    {
        string d = System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(cfgPath)) ?? ".";
        return System.IO.Path.GetFileName(d) == "config" ? System.IO.Path.GetDirectoryName(d) ?? d : d;
    }

    public static UmbraConfig LoadConfig(string path)
    {
        object? loaded = Py.Or(LoadYaml(path), new JsonMap());
        JsonMap raw = loaded as JsonMap ?? throw new UmbraException($"config {path} is not a mapping");
        JsonMap prod = MapOrEmpty(raw.Get("production"));
        var production = new ModelInfo
        {
            Id = "production",
            Role = "production",
            DisplayName = Py.Str(Py.Or(prod.Get("display_name"), prod.Get("model_name"), prod.Get("deployment_name"), "production")),
            Model = Py.Str(Py.Or(prod.Get("model_name"), prod.Get("deployment_name"), prod.Get("model"), "production")),
            ProviderType = Py.Str(Py.Or(prod.Get("type"), "foundry")),
            Pricing = MapOrEmpty(prod.Get("pricing")).Clone(),
            DryRun = MapOrEmpty(prod.Get("dry_run")).Clone(),
        };
        var cands = new List<ModelInfo>();
        if (Py.Or(raw.Get("candidates"), new List<object?>()) is List<object?> list)
        {
            foreach (object? item in list)
            {
                JsonMap c = item as JsonMap ?? throw new UmbraException("candidates entries must be mappings");
                if (!c.ContainsKey("id"))
                {
                    throw new UmbraException("candidate without 'id'");
                }
                string id = Py.Str(c["id"]);
                cands.Add(new ModelInfo
                {
                    Id = id,
                    Role = "candidate",
                    DisplayName = Py.Str(Py.Or(c.Get("display_name"), c["id"])),
                    Model = Py.Str(Py.Or(c.Get("model_name"), c.Get("model"), c.Get("deployment_name"), c["id"])),
                    ProviderType = Py.Str(Py.Or(c.Get("type"), "selfhosted")),
                    Pricing = MapOrEmpty(c.Get("pricing")).Clone(),
                    DryRun = MapOrEmpty(c.Get("dry_run")).Clone(),
                    Enabled = Py.Truthy(Py.GetOr(c, "enabled", true)),
                });
            }
        }
        return new UmbraConfig
        {
            Raw = raw,
            Path = System.IO.Path.GetFullPath(path),
            Root = RepoRootFor(path),
            Production = production,
            Candidates = cands,
        };
    }
}
