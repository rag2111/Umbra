# Acceptance checklist (v0.1.0)

Status legend: ✅ verified in the build environment · 🟡 implemented, verification runs in CI (tool not available offline) · ⚠️ needs a live Azure / provider account

| # | Criterion | Status | Evidence |
|---|---|---|---|
| 1 | Every capability of `fireworks-shadow-eval` exists and works for any provider type | ✅ | Capability matrix in `docs/reference-analysis.md`; dispatcher supports foundry / fireworks (direct + on Foundry) / baseten / selfhosted; readiness checks, policy renderer, converter, mock judge, badges, CSV/JSON/console outputs kept |
| 2 | `terraform validate` passes for `apim.mode = new` and `existing`; existing APIM/Foundry never modified | 🟡 | Static check (`infra/terraform/tests/static_check.py`) passes for both configs; existing APIM/Foundry are `data` sources only. `terraform fmt/validate` runs in CI job `terraform` |
| 3 | Every script exists in Bash and PowerShell with identical flags and output; only `az` + native shell | ✅ Bash / 🟡 PowerShell | 17 command pairs; parity check 333 items OK; Bash suite 246/246 with a fake `az`; Pester + PSScriptAnalyzer in CI |
| 4 | `umbra preflight` runs end-to-end and reports permissions, APIM, Foundry, quota, provider status | ✅ (fixtures) / ⚠️ live | Bash tests: READY and NOT READY scenarios, JSON report written |
| 5 | Python and .NET evaluators produce identical `results.json` schema and scoreboard | ✅ Python / 🟡 .NET | Python reproduces the committed sample byte-for-byte; .NET golden tests + CI parity job compare outputs |
| 6 | Dry-run demo works with no Azure resources | ✅ | `./umbra.sh demo --dry-run` (≈2.5 s) → `results/<run-id>/scoreboard.html`; CI regenerates the committed sample |
| 7 | Docs site renders on GitHub Pages with animated architecture diagram | ✅ static checks | 13 pages, `node --check` on all JS, tag balance, 506 internal links OK; `pages.yml` deploys `docs/` |
| 8 | All text English; UMBRA palette and logo everywhere | ✅ | Docs, scoreboard, emulator UI, CLI colours |
| 9 | No secrets committed; CI green | ✅ / 🟡 | Key Vault placeholders only; gitleaks job in CI; CI first run pending on GitHub |

## Not verifiable offline (by design, reported as N/A rather than invented)

* Fireworks / Baseten region and quota where their APIs do not expose them → `N/A (not exposed by provider)`.
* Live `az --query` results, APIM/Foundry behaviour, Event Hubs delivery, Flex Consumption deployment.
