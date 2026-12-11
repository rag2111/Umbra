"""Static checks of the APIM policy templates (run with pytest or `python -m unittest`).

APIM accepts C# policy expressions (@(...) / @{...}) containing raw '<', '>' and '&&', which are not
well-formed XML. Like the reference repo's render_policies.py, we blank the expressions, render the
placeholders the way Terraform does, and then parse the XML and check APIM constraints.
"""
import base64
import pathlib
import re
import unittest
import xml.dom.minidom

POL = pathlib.Path(__file__).resolve().parents[2] / "infra" / "terraform" / "policies"


def strip_expressions(s: str) -> str:
    out, i = [], 0
    while i < len(s):
        if s.startswith("@(", i) or s.startswith("@{", i):
            open_c = s[i + 1]
            close_c = ")" if open_c == "(" else "}"
            depth, j, in_str = 0, i + 1, None
            while j < len(s):
                ch = s[j]
                if in_str:
                    if ch == "\\":
                        j += 2
                        continue
                    if ch == in_str:
                        in_str = None
                elif ch == '"':
                    in_str = '"'
                elif ch == open_c:
                    depth += 1
                elif ch == close_c:
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            out.append("EXPR")
            i = j + 1
        else:
            out.append(s[i])
            i += 1
    return "".join(out)


def render_candidate_call(cid="fw-llama", ptype="fireworks", model="m", overrides="{}", floor=0):
    t = (POL / "umbra-candidate-call.xml").read_text()
    return (t.replace("__CANDIDATE_ID__", cid).replace("__PROVIDER_TYPE__", ptype).replace("__MODEL__", model)
             .replace("__TIMEOUT__", "120").replace("__CANDIDATES_PATH__", "umbra/openai-candidates")
             .replace("__OVERRIDES_B64__", base64.b64encode(overrides.encode()).decode())
             .replace("__MIN_MAX_TOKENS__", str(floor)))


class PolicyTests(unittest.TestCase):
    def parse(self, text):
        return xml.dom.minidom.parseString(strip_expressions(text))

    def test_all_policies_parse(self):
        for f in POL.glob("*.xml"):
            text = f.read_text()
            text = text.replace("__CANDIDATE_CALLS__", render_candidate_call())
            text = text.replace("__AUTH_CHOOSE__", '<when condition="EXPR"><set-header name="Authorization" exists-action="override"><value>x</value></set-header></when>')
            text = text.replace("__PRODUCTION_BACKEND_ID__", "umbra-production")
            if f.name == "umbra-candidate-call.xml":
                text = "<root>" + render_candidate_call() + "</root>"
            with self.subTest(policy=f.name):
                self.parse(text)

    def test_single_backend_policy(self):
        """APIM allows only one policy inside <backend> (reference repo constraint)."""
        for f in POL.glob("*-policy.xml"):
            dom = self.parse(f.read_text().replace("__AUTH_CHOOSE__", "").replace("__PRODUCTION_BACKEND_ID__", "x"))
            for be in dom.getElementsByTagName("backend"):
                kids = [n for n in be.childNodes if n.nodeType == n.ELEMENT_NODE]
                self.assertLessEqual(len(kids), 1, f.name)

    def test_shadow_is_non_blocking(self):
        frag = (POL / "fragment-umbra-shadow-capture.xml").read_text()
        self.assertNotIn("send-request ", frag)          # blocking call would add latency
        self.assertIn('mode="new"', (POL / "umbra-candidate-call.xml").read_text())
        self.assertIn("send-one-way-request", (POL / "umbra-candidate-call.xml").read_text())
        self.assertIn("log-to-eventhub", (POL / "fragment-umbra-capture-log.xml").read_text())
        self.assertIn("preserveContent: true", frag)

    def test_named_values_referenced(self):
        text = "".join(f.read_text() for f in POL.glob("*.xml"))
        for nv in ["umbra-sampling-percent", "umbra-shadow-enabled", "umbra-include-operations",
                   "umbra-redact-pii", "umbra-max-body-chars", "umbra-production-deployment"]:
            self.assertIn("{{" + nv + "}}", text)
        self.assertTrue(set(re.findall(r"\{\{([a-z0-9-]+)\}\}", text)) <= {
            "umbra-sampling-percent", "umbra-shadow-enabled", "umbra-include-operations", "umbra-redact-pii",
            "umbra-max-body-chars", "umbra-production-deployment", "umbra-gateway-url", "umbra-shadow-subscription-key"})


if __name__ == "__main__":
    unittest.main()
