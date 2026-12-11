using System.Text;

namespace Umbra.Evaluator;

/// <summary>Semantic similarity: deterministic hashed-feature cosine (SPEC §5, Python <c>similarity.py</c>).</summary>
public static class Similarity
{
    public const int Dim = 4096;
    public const string MethodHash = "hash-cosine-v1";

    public static uint Fnv1a32(byte[] data)
    {
        uint h = 0x811C9DC5;
        unchecked
        {
            foreach (byte b in data)
            {
                h ^= b;
                h *= 0x01000193;
            }
        }
        return h;
    }

    public static List<string> Features(string text)
    {
        List<string> toks = TextUtil.Words(text);
        var feats = new List<string>();
        foreach (string t in toks)
        {
            feats.Add("w:" + t);
        }
        for (int i = 0; i < toks.Count - 1; i++)
        {
            feats.Add("b:" + toks[i] + " " + toks[i + 1]);
        }
        foreach (string t in toks)
        {
            string p = "^" + t + "$";
            for (int i = 0; i < p.Length - 2; i++)
            {
                feats.Add("c:" + p.Substring(i, 3));
            }
        }
        return feats;
    }

    public static long[] HashVector(string text)
    {
        var vec = new long[Dim];
        foreach (string f in Features(text))
        {
            vec[Fnv1a32(Encoding.UTF8.GetBytes(f)) % Dim] += 1;
        }
        return vec;
    }

    public static double CosineInt(long[] a, long[] b)
    {
        long dot = 0;
        long na = 0;
        long nb = 0;
        for (int i = 0; i < Dim; i++)
        {
            dot += a[i] * b[i];
            na += a[i] * a[i];
            nb += b[i] * b[i];
        }
        if (na == 0 && nb == 0)
        {
            return 1.0;
        }
        if (na == 0 || nb == 0)
        {
            return 0.0;
        }
        return Py.Min(1.0, (double)dot / (Math.Sqrt((double)na) * Math.Sqrt((double)nb)));
    }

    public static double HashSimilarity(string a, string b) => CosineInt(HashVector(a), HashVector(b));

    public static double CosineFloat(IReadOnlyList<double> a, IReadOnlyList<double> b)
    {
        double dot = 0;
        int n = Math.Min(a.Count, b.Count);
        for (int i = 0; i < n; i++)
        {
            dot += a[i] * b[i];
        }
        double sa = 0;
        foreach (double x in a)
        {
            sa += x * x;
        }
        double sb = 0;
        foreach (double y in b)
        {
            sb += y * y;
        }
        double na = Math.Sqrt(sa);
        double nb = Math.Sqrt(sb);
        if (na == 0 || nb == 0)
        {
            return 0.0;
        }
        return Py.Max(-1.0, Py.Min(1.0, dot / (na * nb)));
    }
}
