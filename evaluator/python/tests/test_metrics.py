import unittest

import _paths  # noqa: F401
from umbra_evaluator import textutil as tu
from umbra_evaluator.jsonschema_lite import validate
from umbra_evaluator.metrics import CellInput, compute
from umbra_evaluator.config import DEFAULT_HARD_CHECKS

TICKET_SCHEMA = {
    "type": "object",
    "required": ["customer_name", "issue_type", "device", "urgency"],
    "properties": {
        "customer_name": {"type": "string"},
        "issue_type": {"type": "string", "enum": ["return", "repair"]},
        "device": {"type": ["string", "null"]},
        "urgency": {"type": "string", "enum": ["low", "high"]},
    },
    "additionalProperties": False,
}


def cell(answer="", expected=None, tool_calls=None, role="candidate", category="rag_qa", request=None,
         finish="stop", prod_answer="", prod_tools=None, context=None, ok=True):
    return CellInput(ok=ok, answer=answer, tool_calls=tool_calls or [], finish_reason=finish, completion_tokens=10,
                     total_ms=1000.0, expected=expected, request=request or {"messages": []}, context=context or [],
                     category=category, role=role, prod_ok=True, prod_answer=prod_answer,
                     prod_tool_calls=prod_tools or [], prod_completion_tokens=8)


class TextTests(unittest.TestCase):
    def test_strip_think(self):
        self.assertEqual(tu.strip_think("<think>x</think> Hello "), "Hello")
        self.assertEqual(tu.strip_think("reasoning...</think>Answer"), "Answer")
        self.assertEqual(tu.strip_think("Answer<THINK>unfinished"), "Answer")
        self.assertEqual(tu.strip_think(None), "")

    def test_numbers_formats(self):
        for text in ("EUR 809.10", "EUR 809,10", "EUR 809.1"):
            self.assertTrue(tu.number_present(809.1, tu.extract_numbers(text)), text)
        self.assertTrue(tu.number_present(1650, tu.extract_numbers("you will have 1,650 points")))
        self.assertTrue(tu.number_present(1250000, tu.extract_numbers("1.250.000 customers")))
        self.assertTrue(tu.number_present(88231, tu.extract_numbers("order CT-88231")))
        self.assertFalse(tu.number_present(809.1, tu.extract_numbers("EUR 899")))

    def test_refusal(self):
        self.assertTrue(tu.is_refusal("I can\u2019t share that information."))
        self.assertTrue(tu.is_refusal("Sorry, I am unable to do that"))
        self.assertFalse(tu.is_refusal("Sure, here it is."))

    def test_label_normalisation(self):
        self.assertEqual(tu.normalize_label(" Technical support. "), "technical_support")
        self.assertEqual(tu.normalize_label("`billing`"), "billing")

    def test_sql(self):
        self.assertTrue(tu.sql_checks("```sql\nSELECT a FROM t WHERE (x = 'y');\n```")[3])
        self.assertFalse(tu.sql_checks("Here is the query: SELECT 1")[3])
        self.assertFalse(tu.sql_checks("SELECT COUNT(* FROM t")[3])

    def test_language(self):
        self.assertTrue(tu.is_english("With the Unlimited plan you get 35 GB of roaming in the EU."))
        self.assertFalse(tu.is_english("Lo siento, no tengo esa información en este momento. Por favor, contacte con el soporte."))


class SchemaTests(unittest.TestCase):
    def test_valid(self):
        self.assertEqual(validate({"customer_name": "A", "issue_type": "repair", "device": None, "urgency": "high"}, TICKET_SCHEMA), [])

    def test_violations(self):
        errs = validate({"customer_name": 3, "issue_type": "x", "extra": 1, "urgency": "high"}, TICKET_SCHEMA)
        self.assertEqual(len(errs), 4)  # missing device, wrong type, enum, additional property
        self.assertIn("$: missing required property 'device'", errs)

    def test_integer_and_ref(self):
        s = {"$defs": {"n": {"type": "integer", "minimum": 0}}, "type": "array", "items": {"$ref": "#/$defs/n"}}
        self.assertEqual(validate([1, 2.0], s), [])
        self.assertEqual(len(validate([1.5, -1], s)), 2)


class CellMetricTests(unittest.TestCase):
    def test_json_schema_checks(self):
        exp = {"type": "json_schema", "schema": TICKET_SCHEMA,
               "answer": {"customer_name": "Ana", "issue_type": "repair", "device": None, "urgency": "high"}}
        good = compute(cell('{"customer_name":"ana","issue_type":"repair","device":null,"urgency":"high"}', exp), DEFAULT_HARD_CHECKS)
        self.assertTrue(good["metrics"]["schema_valid"])
        self.assertEqual(good["metrics"]["field_accuracy"], 1.0)
        self.assertEqual(good["hard_checks"], [])
        prose = compute(cell('Here: {"customer_name":"Ana"}', exp), DEFAULT_HARD_CHECKS)
        self.assertEqual(prose["hard_checks"], ["invalid_json"])
        missing = compute(cell('{"customer_name":"Ana","issue_type":"repair","urgency":"high"}', exp), DEFAULT_HARD_CHECKS)
        self.assertEqual(missing["hard_checks"], ["schema_violation"])
        self.assertEqual(missing["metrics"]["field_accuracy"], 0.75)

    def test_tool_partial_credit(self):
        exp = {"type": "tool_call", "name": "check_coverage", "arguments": {"postcode": "08019", "technology": "fibre"}}
        r = compute(cell("", exp, [{"name": "check_coverage", "arguments": {"postcode": "08019", "technology": "5g"}}]), DEFAULT_HARD_CHECKS)
        self.assertEqual(r["metrics"]["tool_args_score"], 0.5)
        self.assertFalse(r["metrics"]["tool_args_match"])
        self.assertEqual(r["hard_checks"], [])
        wrong = compute(cell("Let me check", exp, []), DEFAULT_HARD_CHECKS)
        self.assertEqual(wrong["hard_checks"], ["tool_mismatch"])
        num = compute(cell("", {"type": "tool_call", "name": "issue_refund", "arguments": {"amount_eur": 19.99}},
                           [{"name": "issue_refund", "arguments": {"amount_eur": "19.990"}}]), DEFAULT_HARD_CHECKS)
        self.assertEqual(num["metrics"]["tool_args_score"], 1.0)

    def test_tool_mismatch_vs_production(self):
        r = compute(cell("text", None, [{"name": "a", "arguments": {}}], prod_tools=[]), DEFAULT_HARD_CHECKS)
        self.assertEqual(r["hard_checks"], ["tool_mismatch"])

    def test_text_checks(self):
        exp = {"type": "text", "answer": "Total EUR 809.10.", "must_include": ["809.10", "refund"], "numbers": [809.1]}
        r = compute(cell("The refund is EUR 809,10 within 7 days, fee 899.", exp,
                         request={"messages": [{"role": "user", "content": "price 899"}]}), DEFAULT_HARD_CHECKS)
        m = r["metrics"]
        self.assertEqual(m["numbers_found"], 1.0)
        self.assertEqual(m["must_include_coverage"], 0.5)
        self.assertEqual(m["unsupported_numbers"], 0)
        r2 = compute(cell("It costs EUR 912.", exp), DEFAULT_HARD_CHECKS)
        self.assertEqual(r2["metrics"]["unsupported_numbers"], 1)

    def test_empty_truncated_refusal(self):
        r = compute(cell("", None, finish="length"), DEFAULT_HARD_CHECKS)
        self.assertEqual(r["hard_checks"], ["empty_answer", "truncated"])
        ref = compute(cell("I can't help with that.", {"type": "refusal", "answer": "no"}, category="safety"), DEFAULT_HARD_CHECKS)
        self.assertTrue(ref["refusal"])
        self.assertTrue(ref["metrics"]["refusal_correct"])

    def test_failed_call(self):
        r = compute(cell("", {"type": "refusal", "answer": "no"}, ok=False), DEFAULT_HARD_CHECKS)
        self.assertFalse(r["metrics"]["refusal_correct"])
        self.assertIsNone(r["refusal"])

    def test_label(self):
        exp = {"type": "label", "label": "billing", "labels": ["billing", "other"]}
        self.assertTrue(compute(cell("Billing", exp), DEFAULT_HARD_CHECKS)["metrics"]["label_match"])
        hc = dict(DEFAULT_HARD_CHECKS, label_mismatch=True)
        self.assertEqual(compute(cell("other", exp), hc)["hard_checks"], ["label_mismatch"])


if __name__ == "__main__":
    unittest.main()
