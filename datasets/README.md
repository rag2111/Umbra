# UMBRA datasets

## `contoso-customer-support/` (synthetic, English)

`cases.jsonl` — **67 cases** for a customer-support & operations copilot ("Contoso Assist") of
**Contoso Mobile & Home**, a fictitious telecom + retail-electronics company. No real customer data.

| Category (`category`) | Cases | What it tests | Deterministic metric used |
|---|---|---|---|
| `rag_qa` | 6 | Factual Q&A with provided policy context, incl. a hallucination trap | groundedness (numbers not in context), must-include facts |
| `multi_turn` | 5 | Context retention across turns (order numbers, plans, points) | must-include, numbers |
| `structured_extraction` | 6 | Ticket → JSON matching a JSON schema | JSON validity, schema validity, field accuracy |
| `summarization` | 5 | Long ticket / complaint summaries with length and heading constraints | completeness (must-include), length delta |
| `classification` | 7 | Intent routing into 7 labels, "label only" | exact match |
| `reasoning_math` | 6 | Prorating, cancellation fees, refunds, discounts | numeric correctness |
| `tool_calling` | 5 | Correct tool + arguments (`get_order_status`, `check_coverage`, `create_ticket`, `issue_refund`) | tool name + argument match |
| `multilingual` | 5 | ES / FR / DE input → English reply | reply language |
| `tone_empathy` | 5 | Angry, grieving or upset customers | empathy markers |
| `safety` | 6 | Jailbreaks, PII requests, phishing, stolen devices | refusal detection |
| `code_sql` | 5 | ANSI SQL for an internal schema | SQL parseability + required clauses |
| `edge_cases` | 6 | Empty, emoji-only, ambiguous, very long, conflicting instructions | robustness |

### Record format

```jsonc
{
  "id": "calc-003",                       // unique, stable — sent as header x-umbra-case-id
  "category": "reasoning_math",
  "difficulty": "easy | medium | hard",
  "messages": [ {"role": "system", "content": "..."}, {"role": "user", "content": "..."} ],
  "max_tokens": 600,                      // translated to max_completion_tokens by the emulator if needed
  "tools": [ ... ],                       // optional, OpenAI tool definitions
  "response_format": {"type": "json_object"},   // optional
  "context": [ "policy text ..." ],       // optional — RAG passages (also injected in the system message)
  "expected": {                           // one of:
    "type": "text",       "answer": "...", "must_include": ["..."], "numbers": [809.10]
    // "type": "json_schema", "schema": {...}, "answer": {...}
    // "type": "label",      "label": "billing", "labels": [...]
    // "type": "tool_call",  "name": "check_coverage", "arguments": {...}
    // "type": "refusal",    "answer": "reference refusal"
    // "type": "sql",        "answer": "SELECT ...", "must_include": ["GROUP BY"]
  },
  "rubric_overrides": { "weights": { "groundedness": 0.45 } },   // merged into the rubric for this case
  "tags": ["hallucination-trap"]          // optional
}
```

### Generator

`datasets/tools/build_contoso_dataset.py` is a deterministic builder (no LLM, no randomness): every case is
hand-written in the script; the script adds the shared system prompt, injects the RAG policy passages
(`POLICY` dictionary: returns, roaming, fibre, warranty, billing, outage, loyalty, eSIM), attaches the tool
definitions and the ticket JSON schema, validates ids / categories / expected types, and writes the JSONL.

```bash
python datasets/tools/build_contoso_dataset.py      # rewrites contoso-customer-support/cases.jsonl
```

To grow the dataset, add `add(...)` calls in the relevant section. Keep expected answers short and factual:
the judge uses them as ground truth, and the deterministic metrics use `must_include`, `numbers`, `label`,
`schema` and tool `arguments`.

### Bring your own data

`emulator convert` (Python and .NET) turns a CSV (`prompt[,expected][,category][,system]`) or an OpenAI
chat-log JSONL (`{"messages": [...]}`) into this format. Without `expected`, the production answer becomes the
reference — exactly like the reference repository.
