using System;
using System.Collections.Generic;
using System.Linq;

namespace Umbra.Emulator;

/// <summary>Thread-safe progress state shared by the CLI and the mini web UI (<c>/status</c> JSON); port of <c>status.py</c>.</summary>
public sealed class EmulatorStatus
{
    private sealed class ModelState
    {
        public long Done;
        public long Ok;
        public long Errors;
        public readonly List<double> Latencies = new();
    }

    private readonly object _lock = new();
    private readonly List<string> _order = new();
    private readonly Dictionary<string, ModelState> _models = new(StringComparer.Ordinal);
    private string _mode = "idle";
    private long _total;
    private double? _started;
    private double? _finished;
    private string? _output;

    private static double Now() => (DateTime.UtcNow - DateTime.UnixEpoch).TotalSeconds;

    /// <summary>Python <c>_pct</c>: linear interpolation percentile rounded with built-in <c>round(x, 1)</c>.</summary>
    public static double? Pct(IReadOnlyList<double> values, int p)
    {
        if (values.Count == 0)
        {
            return null;
        }
        var v = values.ToList();
        v.Sort();
        double k = (double)((long)(v.Count - 1) * p) / 100.0;
        int f = (int)k;
        int c = Math.Min(f + 1, v.Count - 1);
        return PyFloat.PyRound(v[f] + ((v[c] - v[f]) * (k - f)), 1);
    }

    public void Start(string mode, long total, IEnumerable<string> models)
    {
        lock (_lock)
        {
            _mode = mode;
            _total = total;
            _started = Now();
            _finished = null;
            _order.Clear();
            _models.Clear();
            foreach (string m in models)
            {
                if (!_models.ContainsKey(m))
                {
                    _order.Add(m);
                }
                _models[m] = new ModelState();
            }
        }
    }

    public void Record(string model, bool ok, double? latencyMs)
    {
        lock (_lock)
        {
            if (!_models.TryGetValue(model, out ModelState? m))
            {
                m = new ModelState();
                _models[model] = m;
                _order.Add(model);
            }
            m.Done++;
            if (ok)
            {
                m.Ok++;
            }
            else
            {
                m.Errors++;
            }
            if (latencyMs is double lat)
            {
                m.Latencies.Add(lat);
            }
        }
    }

    public void Finish(string? output = null)
    {
        lock (_lock)
        {
            _finished = Now();
            _output = output;
        }
    }

    public PyDict Snapshot()
    {
        lock (_lock)
        {
            var models = new PyDict();
            long done = 0;
            foreach (string k in _order)
            {
                ModelState m = _models[k];
                List<double> lat = m.Latencies;
                var recent = lat.Skip(Math.Max(0, lat.Count - 60)).Select(x => (object?)PyFloat.PyRound(x, 1)).ToList();
                models[k] = new PyDict
                {
                    { "done", m.Done },
                    { "ok", m.Ok },
                    { "errors", m.Errors },
                    { "p50", Pct(lat, 50) },
                    { "p95", Pct(lat, 95) },
                    { "recent", recent },
                };
                done += m.Done;
            }
            object elapsed = _started is double st ? (object)PyFloat.PyRound((_finished ?? Now()) - st, 1) : (object)0L;
            return new PyDict
            {
                { "mode", _mode },
                { "total", _total },
                { "done", done },
                { "models", models },
                { "elapsed_s", elapsed },
                { "finished", _finished is not null },
                { "output", _output },
            };
        }
    }
}
