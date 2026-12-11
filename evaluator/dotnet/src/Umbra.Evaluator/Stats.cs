namespace Umbra.Evaluator;

/// <summary>Statistics helpers (SPEC §9). Sums are always accumulated left to right in the given order.</summary>
public static class Stats
{
    public static double FsumOrdered(IEnumerable<double> values)
    {
        double s = 0.0;
        foreach (double v in values)
        {
            s += v;
        }
        return s;
    }

    public static double? Mean(IReadOnlyCollection<double> values)
    {
        if (values.Count == 0)
        {
            return null;
        }
        return FsumOrdered(values) / values.Count;
    }

    /// <summary>Linear interpolation between closest ranks.</summary>
    public static double? Percentile(IEnumerable<double> values, double p)
    {
        var v = values.ToList();
        if (v.Count == 0)
        {
            return null;
        }
        v.Sort();
        double k = (v.Count - 1) * (p / 100.0);
        double f = Math.Floor(k);
        double c = Math.Ceiling(k);
        if (f == c)
        {
            return v[(int)k];
        }
        return v[(int)f] + (v[(int)c] - v[(int)f]) * (k - f);
    }

    public static double? Median(IEnumerable<double> values) => Percentile(values, 50.0);

    public static double? Ratio(double num, double den) => den == 0 ? null : num / den;
}
