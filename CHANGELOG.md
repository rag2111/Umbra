# Changelog

All notable changes to UMBRA are documented here. Format: [Keep a Changelog](https://keepachangelog.com/), versioning: SemVer.

## [Unreleased]

### Added
- `clean traces` command (Bash and PowerShell): deletes the capture blobs (optionally only under a `--prefix`) and, with `--local`, the downloaded copies in `.umbra/captures/`, so a new analysis starts from a clean set of captures.

## [0.1.0] - 2026-12-11

### Added
- Reference analysis of `fireworks-shadow-eval` and capability mapping (`docs/reference-analysis.md`), decision log.
- Single configuration `config/umbra.config.yaml` with JSON schema, commented example and rubrics.
- APIM policy fragments `umbra-shadow-capture`, `umbra-capture-log`, `umbra-capture-error`; `eventhub` and `apim-fanout` shadow modes.
- Terraform modules: core, apim (new | existing), production_backend, candidates, capture, dispatcher, scoreboard_hosting, rbac, observability.
- Shadow Dispatcher (Python; Azure Functions Flex Consumption or Container App Job) for `foundry`, `fireworks`, `baseten`, `selfhosted` candidates.
- Bash and PowerShell CLI: preflight, checks (permissions, apim, foundry, quota, provider), provider register/models, candidates, deploy, env, smoke, evaluate, demo, destroy, config validate, policy render.
- Python and .NET evaluators (LLM judge + deterministic metrics, pairwise with position-bias mitigation, plugins) and shared branded scoreboard.
- Python and .NET emulators with live UI and `--dry-run`.
- Synthetic Contoso customer-support dataset (67 cases, 12 categories).
- GitHub Pages documentation site with animated architecture diagram; CI and Pages workflows.
