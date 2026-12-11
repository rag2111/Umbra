using System.Text.RegularExpressions;
using Umbra.Evaluator;

namespace Umbra.Examples;

/// <summary>
/// Example UMBRA custom metric plugin (port of evaluator/python/examples/word_count_metric.py).
///
/// Build it, then:
///   umbra-evaluator run ... --plugin examples/WordCountMetric/bin/Release/net8.0/WordCountMetric.dll:Umbra.Examples.WordCountMetric
/// or list the same spec in a rubric under <c>plugins:</c>.
/// Results land in results.json under cases[].calls[].&lt;cell&gt;.metrics.custom.word_count.
/// </summary>
public sealed class WordCountMetric : IUmbraMetric
{
    private static readonly Regex Word = new("[A-Za-z0-9']+", RegexOptions.CultureInvariant);

    private readonly int _maxWords;

    public WordCountMetric() : this(120)
    {
    }

    public WordCountMetric(int maxWords)
    {
        _maxWords = maxWords;
    }

    public string Id => "word_count";

    public IDictionary<string, object?> Compute(MetricContext ctx)
    {
        int n = Word.Matches(ctx.Answer ?? "").Count;
        int? prod = ctx.ProductionAnswer is not null ? (int?)Word.Matches(ctx.ProductionAnswer).Count : null;
        return new Dictionary<string, object?>
        {
            ["words"] = n,
            ["within_limit"] = n <= _maxWords,
            ["ratio_vs_production"] = prod is > 0 ? (double?)((double)n / prod.Value) : null,
        };
    }
}
