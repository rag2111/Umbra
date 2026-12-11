using System;
using System.Globalization;
using System.Numerics;

namespace Umbra.Emulator;

/// <summary>Python-compatible float formatting and rounding (SPEC §2.1, §2.3).</summary>
public static class PyFloat
{
    /// <summary>Shortest round-trip decimal of |x|: <c>|x| = 0.DIGITS × 10^DecPt</c>; digits have no leading or
    /// trailing zeros ("0" with DecPt 1 for zero). Same digits as Python <c>repr</c>.</summary>
    public static (bool Negative, string Digits, int DecPt) Shortest(double x)
    {
        if (double.IsNaN(x) || double.IsInfinity(x))
        {
            throw new ArgumentException("value is not finite", nameof(x));
        }
        bool neg = double.IsNegative(x);
        string r = Math.Abs(x).ToString("R", CultureInfo.InvariantCulture);
        int exp = 0;
        string mant = r;
        int ePos = r.IndexOfAny(new[] { 'E', 'e' });
        if (ePos >= 0)
        {
            exp = int.Parse(r.Substring(ePos + 1), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
            mant = r.Substring(0, ePos);
        }
        int dot = mant.IndexOf('.');
        string intPart = dot >= 0 ? mant.Substring(0, dot) : mant;
        string frac = dot >= 0 ? mant.Substring(dot + 1) : string.Empty;
        string digits = intPart + frac;
        int decPt = intPart.Length + exp;
        int lead = 0;
        while (lead < digits.Length && digits[lead] == '0')
        {
            lead++;
        }
        digits = digits.Substring(lead).TrimEnd('0');
        decPt -= lead;
        if (digits.Length == 0)
        {
            return (neg, "0", 1);
        }
        return (neg, digits, decPt);
    }

    /// <summary>Python <c>repr(float)</c> / <c>str(float)</c>.</summary>
    public static string Repr(double x)
    {
        if (double.IsNaN(x))
        {
            return "nan";
        }
        if (double.IsPositiveInfinity(x))
        {
            return "inf";
        }
        if (double.IsNegativeInfinity(x))
        {
            return "-inf";
        }
        var (neg, d, p) = Shortest(x);
        string sign = neg ? "-" : string.Empty;
        if (d == "0")
        {
            return sign + "0.0";
        }
        if (p <= -4 || p > 16)
        {
            int e = p - 1;
            string m = d.Length > 1 ? d.Substring(0, 1) + "." + d.Substring(1) : d;
            return sign + m + "e" + (e < 0 ? "-" : "+") + Math.Abs(e).ToString("00", CultureInfo.InvariantCulture);
        }
        return sign + PlainDigits(d, p, pointZero: true);
    }

    /// <summary>Python <c>json.dumps(float)</c>: repr, with NaN / Infinity / -Infinity.</summary>
    public static string JsonRepr(double x)
    {
        if (double.IsNaN(x))
        {
            return "NaN";
        }
        if (double.IsPositiveInfinity(x))
        {
            return "Infinity";
        }
        if (double.IsNegativeInfinity(x))
        {
            return "-Infinity";
        }
        return Repr(x);
    }

    /// <summary>SPEC §2.3 <c>fmt</c> (Python <c>compact</c>): plain notation, no exponent, no trailing zeros,
    /// integral values without ".0", -0 as 0.</summary>
    public static string Plain(double x)
    {
        if (double.IsNaN(x))
        {
            return "NaN";
        }
        if (double.IsPositiveInfinity(x))
        {
            return "Infinity";
        }
        if (double.IsNegativeInfinity(x))
        {
            return "-Infinity";
        }
        if (x == 0.0)
        {
            return "0";
        }
        var (neg, d, p) = Shortest(x);
        return (neg ? "-" : string.Empty) + PlainDigits(d, p, pointZero: false);
    }

    private static string PlainDigits(string d, int p, bool pointZero)
    {
        if (p <= 0)
        {
            return "0." + new string('0', -p) + d;
        }
        if (p >= d.Length)
        {
            return d + new string('0', p - d.Length) + (pointZero ? ".0" : string.Empty);
        }
        return d.Substring(0, p) + "." + d.Substring(p);
    }

    /// <summary>SPEC §2.1 <c>round(x, n)</c>: <c>float(Decimal(repr(x)).quantize(10^-n, ROUND_HALF_UP))</c>.</summary>
    public static double RoundHalfUp(double x, int places)
    {
        if (double.IsNaN(x) || double.IsInfinity(x))
        {
            return x;
        }
        var (neg, d, p) = Shortest(x);
        if (d == "0")
        {
            return neg ? -0.0 : 0.0;
        }
        int point = p + places;
        string kept;
        int next;
        if (point < 0)
        {
            kept = "0";
            next = 0;
        }
        else if (point == 0)
        {
            kept = "0";
            next = d[0] - '0';
        }
        else if (point >= d.Length)
        {
            kept = d + new string('0', point - d.Length);
            next = 0;
        }
        else
        {
            kept = d.Substring(0, point);
            next = d[point] - '0';
        }
        BigInteger q = BigInteger.Parse(kept, NumberStyles.None, CultureInfo.InvariantCulture);
        if (next >= 5)
        {
            q += BigInteger.One;
        }
        string qs = q.ToString(CultureInfo.InvariantCulture);
        if (qs.Length > 28)
        {
            // Python's default decimal context (prec 28) signals InvalidOperation here.
            throw new InvalidOperationException("decimal.InvalidOperation: quantize result exceeds 28 digits");
        }
        string s = InsertPoint(qs, places);
        return double.Parse((neg ? "-" : string.Empty) + s, NumberStyles.Float, CultureInfo.InvariantCulture);
    }

    /// <summary>Python <c>f"{x:.{n}f}"</c>: exact binary value rounded half-even.</summary>
    public static string FormatFixed(double x, int n)
    {
        if (double.IsNaN(x))
        {
            return "nan";
        }
        if (double.IsPositiveInfinity(x))
        {
            return "inf";
        }
        if (double.IsNegativeInfinity(x))
        {
            return "-inf";
        }
        bool neg = double.IsNegative(x);
        long bits = BitConverter.DoubleToInt64Bits(x);
        int rawExp = (int)((bits >> 52) & 0x7FF);
        long fraction = bits & 0xFFFFFFFFFFFFFL;
        BigInteger mantissa;
        int e2;
        if (rawExp == 0)
        {
            mantissa = new BigInteger(fraction);
            e2 = -1074;
        }
        else
        {
            mantissa = new BigInteger(fraction | (1L << 52));
            e2 = rawExp - 1075;
        }
        BigInteger num = mantissa * BigInteger.Pow(10, n);
        BigInteger q;
        if (e2 >= 0)
        {
            q = num << e2;
        }
        else
        {
            BigInteger den = BigInteger.One << -e2;
            q = BigInteger.DivRem(num, den, out BigInteger rem);
            int c = (rem * 2).CompareTo(den);
            if (c > 0 || (c == 0 && !q.IsEven))
            {
                q += BigInteger.One;
            }
        }
        return (neg ? "-" : string.Empty) + InsertPoint(q.ToString(CultureInfo.InvariantCulture), n);
    }

    /// <summary>Python built-in <c>round(x, n)</c> (exact, half-even).</summary>
    public static double PyRound(double x, int n)
    {
        if (double.IsNaN(x) || double.IsInfinity(x))
        {
            return x;
        }
        return double.Parse(FormatFixed(x, n), NumberStyles.Float, CultureInfo.InvariantCulture);
    }

    private static string InsertPoint(string digits, int places)
    {
        if (places <= 0)
        {
            return digits;
        }
        string s = digits.PadLeft(places + 1, '0');
        return s.Substring(0, s.Length - places) + "." + s.Substring(s.Length - places);
    }
}
