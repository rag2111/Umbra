"""Writers: results.json, results.csv, scoreboard.html and the console leaderboard (SPEC §10–11)."""
from __future__ import annotations

import base64
import os
import sys
from pathlib import Path

from .canonical import dumps, fmt_num

JSON_PLACEHOLDER = "/*__UMBRA_RESULTS_JSON__*/null"
LOGO_PLACEHOLDER = "__UMBRA_LOGO_DATA_URI__"
TEMPLATE_REL = Path("scoreboard/template/scoreboard.html")
LOGO_REL = Path("docs/assets/umbra-logo-small.png")
SCHEMA_REL = Path("evaluator/schema/results.schema.json")


def results_text(doc: dict) -> str:
    return dumps(doc) + "\n"


def find_repo_file(rel: Path, env: str | None = None, hints: list[Path] | None = None) -> Path | None:
    if env and os.environ.get(env):
        p = Path(os.environ[env])
        return p if p.exists() else None
    starts = list(hints or []) + [Path.cwd(), Path(__file__).resolve().parent]
    for s in starts:
        d = s.resolve()
        for cand in [d, *d.parents]:
            if (cand / rel).exists():
                return cand / rel
    return None


# ---------------------------------------------------------------- CSV
CSV_BASE = ["run_id", "case_id", "category", "difficulty", "correlation_id", "repetition", "model_id", "role",
            "status", "http_status", "passed", "weighted_score", "pairwise", "similarity", "latency_ms", "ttft_ms",
            "tokens_in", "tokens_out", "cost", "refusal", "json_valid", "hard_checks", "error"]


def _csv_val(v) -> str:
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return fmt_num(v)
    return str(v)


def _csv_field(s: str) -> str:
    if any(ch in s for ch in [",", '"', "\n", "\r"]):
        return '"' + s.replace('"', '""') + '"'
    return s


def results_csv(doc: dict) -> str:
    crit = [c["id"] for c in doc["config_summary"]["rubric"]["criteria"]]
    header = CSV_BASE + ["score_" + c for c in crit]
    lines = [",".join(header)]
    for case in doc["cases"]:
        for call in case["calls"]:
            cells = [("production", "production", call["production"])]
            cells += [(mid, "candidate", cell) for mid, cell in call["candidates"].items()]
            order = ["production"] + [c["id"] for c in doc["config_summary"]["candidates"]]
            cells.sort(key=lambda x: order.index(x[0]) if x[0] in order else len(order))
            for mid, role, c in cells:
                row = [doc["run_id"], case["case_id"], case["category"], case["difficulty"], call["correlation_id"],
                       call["repetition"], mid, role, c["status"], c["http_status"], c["passed"], c["weighted_score"],
                       c["pairwise"], c["similarity"], c["latency_ms"], c["ttft_ms"], c["tokens_in"], c["tokens_out"],
                       c["cost"], c["refusal"], c["json_valid"], ";".join(c["hard_checks"]), c["error"]]
                row += [c["scores"].get(k) for k in crit]
                lines.append(",".join(_csv_field(_csv_val(v)) for v in row))
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- HTML
def logo_data_uri(path: Path | None) -> str:
    if path is None or not path.exists():
        return ""
    return "data:image/png;base64," + base64.b64encode(path.read_bytes()).decode("ascii")


def embed_json(results_json: str) -> str:
    text = results_json[:-1] if results_json.endswith("\n") else results_json
    return text.replace("</", "<\\/").replace("<!--", "<\\u0021--")


def render_html(template: str, results_json: str, logo_uri: str) -> str:
    html = template.replace(LOGO_PLACEHOLDER, logo_uri)
    i = html.find(JSON_PLACEHOLDER)
    if i < 0:
        raise ValueError("scoreboard template has no JSON placeholder")
    return html[:i] + embed_json(results_json) + html[i + len(JSON_PLACEHOLDER):]


def write_scoreboard(results_json: str, out_html: Path, hints: list[Path] | None = None) -> Path:
    tpl = find_repo_file(TEMPLATE_REL, "UMBRA_SCOREBOARD_TEMPLATE", hints)
    if tpl is None:
        raise FileNotFoundError("scoreboard/template/scoreboard.html not found (set UMBRA_SCOREBOARD_TEMPLATE)")
    logo = find_repo_file(LOGO_REL, "UMBRA_LOGO", hints)
    html = render_html(tpl.read_text(encoding="utf-8"), results_json, logo_data_uri(logo))
    out_html.write_bytes(html.encode("utf-8"))
    return out_html


# ---------------------------------------------------------------- console
def _color() -> bool:
    return sys.stdout.isatty() and not os.environ.get("NO_COLOR")


def _pct(v) -> str:
    return "-" if v is None else f"{v * 100:.1f}%"


def _n(v, d=1) -> str:
    return "-" if v is None else f"{v:.{d}f}"


def console_table(doc: dict) -> str:
    color = _color()
    cur = doc["currency"]
    cols = ["Model", "QI", "Judge", "Pass", "W/T/L", "Sim", "p50 ms", "p95 ms", "TTFT", f"{cur}/1k", "Monthly",
            "Saving", "Err", "Verdict"]
    rows = []
    for m in doc["models"]:
        wtl = "-" if m["role"] == "production" else f"{m['wins']}/{m['ties']}/{m['losses']}"
        verdict = m["recommendation"]["label"]
        if m["badges"]:
            verdict += " [" + ", ".join(b.replace("_", " ").upper() for b in m["badges"]) + "]"
        rows.append([
            m["display_name"] + (" (prod)" if m["role"] == "production" else ""),
            _n(m["quality_index"]), _n(m["judge_score"], 2), _pct(m["pass_rate"]), wtl, _n(m["similarity"], 2),
            _n(m["latency_ms"]["p50"], 0), _n(m["latency_ms"]["p95"], 0), _n(m["ttft_ms"]["p50"], 0),
            _n(m["cost_per_1k"], 3), _n(m["projected_monthly_cost"], 0), _pct(m["savings_pct"]),
            _pct(m["error_rate"]), verdict,
        ])
    widths = [max(len(cols[i]), *(len(r[i]) for r in rows)) for i in range(len(cols))]
    sep = "  "

    def fmt_row(r):
        return sep.join(r[i].ljust(widths[i]) if i in (0, len(cols) - 1) else r[i].rjust(widths[i]) for i in range(len(cols)))

    out = []
    title = f"UMBRA scoreboard — run {doc['run_id']} — {doc['dataset']['cases']} cases / {doc['dataset']['calls']} calls"
    out.append(("\x1b[1;35m" + title + "\x1b[0m") if color else title)
    hdr = fmt_row(cols)
    out.append(("\x1b[1m" + hdr + "\x1b[0m") if color else hdr)
    out.append("-" * len(hdr))
    for m, r in zip(doc["models"], rows):
        line = fmt_row(r)
        if color:
            st = m["recommendation"]["status"]
            code = {"ready_to_replace": "36", "ready_for_subset": "34", "not_ready": "90", "baseline": "37"}[st]
            line = f"\x1b[{code}m{line}\x1b[0m"
        out.append(line)
    if doc["config_summary"]["judge"]["mock"]:
        out.append("! Mock judge: scores are deterministic heuristics, not a quality measure.")
    for w in doc["warnings"]:
        out.append("! " + w)
    rec = doc["summary"]["recommended"]
    if rec:
        out.append(f"Recommended: {rec['display_name']} — {rec['label']}"
                   + (f" ({', '.join(rec['categories'])})" if rec["categories"] else ""))
    return "\n".join(out)
