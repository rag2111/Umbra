# Contributing to UMBRA

Thanks for helping! UMBRA is English-only: code comments, docs, UI text, CLI output and commit messages.

## Ground rules

* **Parity is a feature.** Bash ⇄ PowerShell scripts must keep identical flags, check names, column headers and
  JSON keys (`scripts/tests/check-parity.sh`). Python ⇄ .NET evaluators and emulators must produce identical
  `results.json`, scoreboard and dry-run captures (CI compares them byte-for-byte). Change
  [`evaluator/SPEC.md`](evaluator/SPEC.md) first, then both implementations.
* **Scripts use only Azure CLI + native shell.** No Python/Node in `scripts/`; `jq` must stay optional.
* **Never modify customer resources.** Existing APIM / Foundry are Terraform data sources only.
* **No secrets** in code, tests, fixtures, Terraform variables or outputs. Use Key Vault placeholders.
* **Brand:** use the palette tokens (`--umbra-*`) and keep WCAG AA contrast and `prefers-reduced-motion`.

## Local checks

```bash
python3 -m unittest tests/policies/test_policies.py
(cd evaluator/python && PYTHONPATH=src python3 -m unittest discover -s tests)
(cd emulator/python  && PYTHONPATH=src python3 -m unittest discover -s tests)
(cd dispatcher/python && python3 -m unittest discover -s tests)
python3 infra/terraform/tests/static_check.py && terraform -chdir=infra/terraform validate
bash scripts/tests/run-bash-tests.sh && bash scripts/tests/check-parity.sh
dotnet test evaluator/dotnet/Umbra.Evaluator.sln && dotnet test emulator/dotnet/Umbra.Emulator.sln
pwsh -c "Invoke-Pester ./scripts/tests/Umbra.Tests.ps1"
```

If you change the evaluator, emulator or scoreboard template, regenerate the committed sample
(`docs/sample-scoreboard.html`, `docs/sample-results.json`) with the command in `evaluator/README.md`.

## Adding things

* **A provider type:** dispatcher `providers.py`, Terraform `candidates` module, schema enum, `check provider`,
  docs `providers.html`.
* **A metric:** prefer a plugin (see `evaluator/README.md`). Built-in metrics must be added to both evaluators and the SPEC.
* **A dataset case:** edit `datasets/tools/build_contoso_dataset.py` and re-run it.

## Pull requests

Small, focused PRs with a Conventional-Commit style title (`feat(evaluator): …`, `fix(scripts): …`).
Update `CHANGELOG.md` under *Unreleased*.
