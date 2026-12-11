using System;
using System.Collections.Generic;

namespace Umbra.Emulator;

/// <summary>Dry-run profile (<c>dry_run</c> block merged over the defaults).</summary>
public sealed class Profile
{
    public double Quality { get; set; } = 0.85;

    public double LatencyMs { get; set; } = 600.0;

    public double TokensPerSecond { get; set; } = 100.0;

    public double ErrorRate { get; set; } = 0.01;

    /// <summary>Python <c>_profile(d)</c>.</summary>
    public static Profile From(object? d)
    {
        var p = new Profile();
        foreach (KeyValuePair<string, object?> kv in Py.DictOrEmpty(d))
        {
            if (kv.Value is null)
            {
                continue;
            }
            switch (kv.Key)
            {
                case "quality":
                    p.Quality = Py.ToFloat(kv.Value);
                    break;
                case "latency_ms":
                    p.LatencyMs = Py.ToFloat(kv.Value);
                    break;
                case "tokens_per_second":
                    p.TokensPerSecond = Py.ToFloat(kv.Value);
                    break;
                case "error_rate":
                    p.ErrorRate = Py.ToFloat(kv.Value);
                    break;
            }
        }
        return p;
    }
}

public sealed class SimModel
{
    public SimModel(string modelId, string role, string model, string providerType, Profile profile)
    {
        ModelId = modelId;
        Role = role;
        Model = model;
        ProviderType = providerType;
        Profile = profile;
    }

    public string ModelId { get; }

    public string Role { get; }

    public string Model { get; }

    public string ProviderType { get; }

    public Profile Profile { get; }
}

/// <summary>Config / dataset helpers shared by the emulator commands (port of <c>common.py</c>).</summary>
public static class Common
{
    public static PyDict LoadConfig(string path)
    {
        object? o = YamlMini.Loads(Py.ReadText(path));
        if (!Py.Truthy(o))
        {
            return new PyDict();
        }
        return o as PyDict ?? throw new InvalidOperationException("AttributeError: config root is not a mapping");
    }

    public static List<SimModel> SimModels(PyDict cfg)
    {
        PyDict prod = Py.DictOrEmpty(cfg.Get("production"));
        var models = new List<SimModel>
        {
            new SimModel(
                "production",
                "production",
                Py.Str(Py.Or(prod.Get("model_name"), prod.Get("deployment_name"), "production")),
                Py.Equal(prod.Get("type"), "external") ? "external" : "foundry",
                Profile.From(prod.Get("dry_run"))),
        };
        foreach (object? item in Py.Iter(cfg.Get("candidates")))
        {
            PyDict c = Py.AsDict(item);
            object? enabled = c.ContainsKey("enabled") ? c.Get("enabled") : true;
            if (enabled is bool b && !b)
            {
                continue;
            }
            string id = Py.Str(Py.Require(c, "id"));
            string model = Py.Truthy(Py.Or(c.Get("model_name"), c.Get("model"), c.Get("deployment_name")))
                ? Py.Str(Py.Or(c.Get("model_name"), c.Get("model"), c.Get("deployment_name")))
                : Py.Str(Py.Require(c, "id"));
            models.Add(new SimModel(id, "candidate", model, Py.Str(Py.Or(c.Get("type"), "selfhosted")), Profile.From(c.Get("dry_run"))));
        }
        return models;
    }

    /// <summary>Python <c>load_dataset</c>: one JSON value per non-blank line (Python line splitting and strip).</summary>
    public static List<object?> LoadDataset(string path)
    {
        var cases = new List<object?>();
        foreach (string raw in Py.SplitLines(Py.ReadText(path).TrimStart('\uFEFF')))
        {
            string line = Py.Strip(raw);
            if (line.Length > 0)
            {
                cases.Add(PyJson.Loads(line));
            }
        }
        return cases;
    }

    /// <summary>Python <c>request_body</c>.</summary>
    public static PyDict RequestBody(PyDict c, string? model = null, string tokenParam = "max_tokens")
    {
        var body = new PyDict();
        if (!string.IsNullOrEmpty(model))
        {
            body["model"] = model;
        }
        body["messages"] = Py.Or(c.Get("messages"), new List<object?>());
        if (c.Get("max_tokens") is not null)
        {
            body[tokenParam] = c.Get("max_tokens");
        }
        if (Py.Truthy(c.Get("tools")))
        {
            body["tools"] = c.Get("tools");
        }
        if (Py.Truthy(c.Get("response_format")))
        {
            body["response_format"] = c.Get("response_format");
        }
        return body;
    }
}
