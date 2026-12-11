import unittest

import _paths  # noqa: F401
from umbra_evaluator.canonical import dumps, fmt_num, json_str, rnd, truncate
from umbra_evaluator.stats import mean, median, percentile


class RoundingTests(unittest.TestCase):
    def test_half_away_from_zero(self):
        self.assertEqual(rnd(2.5, 0), 3.0)
        self.assertEqual(rnd(-2.5, 0), -3.0)
        self.assertEqual(rnd(0.125, 2), 0.13)
        self.assertEqual(rnd(1.005, 2), 1.01)  # decimal (shortest repr) based, not binary
        self.assertEqual(rnd(0.12345, 4), 0.1235)
        self.assertEqual(rnd(-0.00001, 4), 0.0)
        self.assertIsNone(rnd(None, 4))
        self.assertEqual(rnd(7, 4), 7)

    def test_fmt_num(self):
        self.assertEqual(fmt_num(7.0), "7")
        self.assertEqual(fmt_num(0.1), "0.1")
        self.assertEqual(fmt_num(6.711e-05), "0.00006711")
        self.assertEqual(fmt_num(1e16), "10000000000000000")
        self.assertEqual(fmt_num(-0.0), "0")
        self.assertEqual(fmt_num(12), "12")
        self.assertEqual(fmt_num(1234.5), "1234.5")


class JsonTests(unittest.TestCase):
    def test_sorted_indented(self):
        self.assertEqual(dumps({"b": 1, "a": [1, 2.5, None, True], "c": {}}),
                         '{\n  "a": [\n    1,\n    2.5,\n    null,\n    true\n  ],\n  "b": 1,\n  "c": {}\n}')

    def test_compact(self):
        self.assertEqual(dumps({"z": "é", "a": []}, indent=None), '{"a":[],"z":"é"}')

    def test_escaping(self):
        self.assertEqual(json_str('a"b\\c\n\t\x01</'), '"a\\"b\\\\c\\n\\t\\u0001</"')

    def test_truncate(self):
        self.assertEqual(truncate("abcdef", 3), "abc…[truncated]")
        self.assertEqual(truncate("abc", 3), "abc")


class StatsTests(unittest.TestCase):
    def test_percentile_linear(self):
        v = [10.0, 20.0, 30.0, 40.0]
        self.assertEqual(percentile(v, 50), 25.0)
        self.assertAlmostEqual(percentile(v, 95), 38.5)
        self.assertEqual(percentile([5.0], 99), 5.0)
        self.assertIsNone(percentile([], 50))
        self.assertEqual(median([3.0, 1.0, 2.0]), 2.0)
        self.assertEqual(mean([1.0, 2.0]), 1.5)


if __name__ == "__main__":
    unittest.main()
