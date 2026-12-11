namespace Umbra.Evaluator;

/// <summary>Cost model (SPEC §8.1, Python <c>pricing.py</c>).</summary>
public static class Pricing
{
    public const double HoursPerMonth = 730.0;

    private static double Num(JsonMap p, string key) => Py.ToDouble(Py.Or(Py.GetOr(p, key, 0L), 0L));

    public static bool IsFixed(JsonMap? pricing) => Num(pricing ?? new JsonMap(), "per_hour") > 0;

    public static bool IsPriced(JsonMap? pricing)
    {
        JsonMap p = pricing ?? new JsonMap();
        if (IsFixed(p))
        {
            return true;
        }
        return Num(p, "input_per_1m") > 0 || Num(p, "output_per_1m") > 0;
    }

    /// <summary>Cost of one successful call in the report currency, or null when unpriced / no usage.</summary>
    public static double? CallCost(JsonMap? pricing, long? promptTokens, long cachedTokens, long? completionTokens, double monthlyRequests)
    {
        JsonMap p = pricing ?? new JsonMap();
        if (!IsPriced(p))
        {
            return null;
        }
        if (IsFixed(p))
        {
            if (monthlyRequests <= 0)
            {
                return null;
            }
            return Py.ToDouble(p["per_hour"]) * HoursPerMonth / monthlyRequests;
        }
        if (promptTokens is null && completionTokens is null)
        {
            return null;
        }
        double pin = Num(p, "input_per_1m");
        double pout = Num(p, "output_per_1m");
        object? pc = p.Get("cached_input_per_1m");
        double pcached = pc is not null ? Py.ToDouble(pc) : pin;
        long prompt = promptTokens ?? 0;
        long cached = Math.Min(Math.Max(0, cachedTokens), prompt);
        long uncached = prompt - cached;
        long output = completionTokens ?? 0;
        return (uncached * pin + cached * pcached + output * pout) / 1000000.0;
    }
}
