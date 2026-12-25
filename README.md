# winpkg-ai

[![CI](https://github.com/axiao01/winpkg-ai/actions/workflows/ci.yml/badge.svg)](https://github.com/axiao01/winpkg-ai/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![PowerShell 5.1 & 7+](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE.svg)](scripts/)

**Deterministic PowerShell tooling + guardrailed AI agent skills for modernizing enterprise Windows application packaging (MECM / ConfigMgr, Microsoft Intune, and PSADT).**

---

## The Problem

Enterprise endpoint engineering teams often maintain hundreds or thousands of Windows application packages built over a decade on top of 10,000-line monolithic PowerShell wrappers (PSADT v3 forks or homegrown templates). When teams try to adopt GenAI coding agents for packaging, they hit five predictable failure modes:

1. **Context bloat & hallucinated APIs**: Feeding a 10,000-line template into an LLM burns context and produces broken calls to deprecated helper functions.
2. **Binary & secret leakage**: Naive uploads risk leaking gigabytes of licensed vendor installers, embedded product keys, service passwords, or internal server topology.
3. **Template drift & dead code**: Years of copy-paste forks make it impossible to know which wrapper functions are still used and which packages can be safely automated.
4. **"Works on my admin laptop" deployments**: Packages tested interactively as a logged-on administrator silently fail when MECM or Intune runs them as `NT AUTHORITY\SYSTEM` in Session 0.
5. **Unverifiable governance**: Teams need reproducible local redaction, deterministic AST analysis, Authenticode signing, and human-approved Pilot rings before anything reaches production endpoints.

## The `winpkg-ai` Approach

`winpkg-ai` splits the problem cleanly: **deterministic PowerShell scripts** handle extraction, secret redaction, AST static analysis, ephemeral Windows Sandbox execution, and detection script generation, while **agent-agnostic AI skills** (`agents/skills/`) consume compact, scrubbed artifacts to research legacy estates, author modern packages, and debug failed sandbox runs.

### End-to-End Pipeline Architecture

```mermaid
flowchart LR
    A["Legacy Package Share<br/>(Scripts + Binaries)"] -->|"01-extract<br/>Export-PackageCorpus.ps1"| B["Lightweight Corpus<br/>+ inventory.csv"]
    B -->|"02-scrub<br/>Invoke-SecretScrub.ps1"| C["Scrubbed Corpus<br/>+ redaction-report.json"]
    C -->|"03-analyze<br/>Invoke-TemplateAstAudit.ps1"| D["AST Audit Report<br/>(Dead Code, Drift, Tiers)"]
    D -->|"Skill: corpus-researcher"| E["Template API Cheat Sheet<br/>+ Migration Plan"]
    E -->|"Skill: app-packager<br/>+ 05-stage"| F["Modern Package<br/>+ MECM Detection<br/>+ Pester Contract"]
    F -->|"04-test<br/>Invoke-SandboxTest.ps1"| G["Windows Sandbox<br/>(SYSTEM + Standard User)"]
    G -->|"Fail -> Logs"| H["Skill: test-debugger"]
    H -->|"Fix & Retry"| F
    G -->|"Pass"| I["PR Review + Authenticode Sign<br/>-> MECM Pilot / Intune Ring 0"]
```

---

## 5-Minute Quick Start

Run the full Extract -> Scrub -> AST Audit -> Sandbox Manifest -> MECM Detection pipeline locally against the included synthetic demo corpus (`examples/synthetic-corpus/`). Works on **Windows PowerShell 5.1** and **PowerShell 7+** with zero external module installs required.

```powershell
# 1. Clone the repository
git clone https://github.com/axiao01/winpkg-ai.git
cd winpkg-ai

# 2. Extract lightweight scripts & configs (skips binaries, emits inventory.csv)
.\scripts\01-extract\Export-PackageCorpus.ps1 `
    -SourcePath .\examples\synthetic-corpus `
    -OutputPath .\tmp\01-extracted

# 3. Scrub secrets and internal hostnames locally before any AI agent reads files
.\scripts\02-scrub\Invoke-SecretScrub.ps1 `
    -InputPath .\tmp\01-extracted `
    -OutputPath .\tmp\02-scrubbed `
    -RedactInternalHosts

# 4. Run PowerShell AST audit for dead functions, template drift, registry usage, and readiness tiers
.\scripts\03-analyze\Invoke-TemplateAstAudit.ps1 `
    -CorpusPath .\tmp\02-scrubbed `
    -TemplateFileName LegacyTemplate.ps1 `
    -OutputPath .\tmp\03-audit

# 5. Generate an ephemeral Windows Sandbox harness (SYSTEM install + Pester contract + uninstall)
.\scripts\04-test\Invoke-SandboxTest.ps1 `
    -PackagePath .\examples\synthetic-corpus\packages\SampleApp-MSI `
    -OutputPath .\tmp\04-sandbox `
    -GenerateOnly

# 6. Generate a standardized MECM/Intune detection script (native check + custom registry tattoo)
.\scripts\05-stage\New-MecmDetectionScript.ps1 `
    -AppName "SampleApp-MSI" `
    -AppVersion "2.4.0" `
    -ProductCode "{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}" `
    -RegistryTattooPath "HKLM:\SOFTWARE\Contoso\Packages\SampleApp-MSI" `
    -OutputPath .\tmp\05-stage\Detect-SampleAppMSI.ps1

# 7. Generate a browsable Markdown CATALOG.md from per-app manifest.yaml files
.\scripts\05-stage\New-PackageCatalog.ps1 `
    -PackagesRoot .\examples\org-monorepo-blueprint\packages `
    -OutputPath .\tmp\05-stage\CATALOG.md

# Or run the full automated verification suite in one command:
powershell -ExecutionPolicy Bypass -File .\tests\Run-ToolkitVerification.ps1
```

---

## Repository Layout

| Path | Purpose |
| :--- | :--- |
| `docs/` | 6 enterprise modernization playbooks (roadmap, architecture, template strategy, 3-tier testing, security & governance, Git repo & versioning strategy) |
| `scripts/01-extract/` | `Export-PackageCorpus.ps1` — extracts text/script files and inventories installer binaries |
| `scripts/02-scrub/` | `Invoke-SecretScrub.ps1` — local secret & internal host redaction with leak-free reports |
| `scripts/03-analyze/` | `Invoke-TemplateAstAudit.ps1` — PowerShell AST analyzer for dead code, template drift, registry ops, and readiness tiers |
| `scripts/04-test/` | `Invoke-SandboxTest.ps1`, `.wsb` template, and Pester v5 `Package.Contract.Tests.ps1` (Tier 1 & Tier 2) |
| `scripts/05-stage/` | `New-MecmDetectionScript.ps1` (standardized native + registry tattoo detection generator) & `New-PackageCatalog.ps1` (auto-generates root `CATALOG.md` from `manifest.yaml` files) |
| `agents/skills/` | Agent-agnostic `SKILL.md` playbooks (`corpus-researcher`, `app-packager`, `test-debugger`) |
| `agents/templates/` | Fill-in `template-api-cheatsheet.md` for distilling monolithic templates into a 1–2 page reference |
| `examples/synthetic-corpus/` | Self-contained synthetic legacy template and 3 realistic mock packages with dummy binaries and fake secrets |
| `examples/org-monorepo-blueprint/` | Copy-paste-ready mini `vendor-app-packages` blueprint (`CODEOWNERS`, auto-generated `CATALOG.md`, and 3 sample apps with `manifest.yaml` + `README.md`) |
| `tests/` | `Run-ToolkitVerification.ps1` — zero-dependency syntax + end-to-end verification suite |

---

## Modernization Playbooks

| Playbook | What It Covers |
| :--- | :--- |
| [01 — Modernization Roadmap](docs/01-modernization-roadmap.md) | 5-phase enterprise adoption plan from discovery to Pilot rollout |
| [02 — Architecture & Artifact Contracts](docs/02-architecture.md) | End-to-end data flow and JSON/CSV schemas across all pipeline stages |
| [03 — Template Modernization](docs/03-template-modernization.md) | Freezing 10k-line legacy templates, 3-layer shared library strategy (PSADT v4 + thin company `.psm1` + per-app wrappers), Rule of 3, framework pinning/bundling, dual MECM/Intune readiness, native + tattoo detection |
| [04 — Three-Tier Testing Strategy](docs/04-testing-strategy.md) | Tier 1 (`SYSTEM` contract), Tier 2 (non-admin runtime smoke), and selective Tier 3 GUI testing |
| [05 — Security & Governance](docs/05-security-and-governance.md) | Local secret scrubbing, vetted binary supply chain, PR gates, Authenticode signing, and ring promotion |
| [06 — Git Repo & Versioning Strategy](docs/06-repo-and-versioning-strategy.md) | Enterprise 2–3 repo GitHub org layout, scaling 1 shared vendor-app repo to 500+ apps, auto-generated `CATALOG.md`, 6-file per-app layout, `manifest.yaml` App Identity Card, side-by-side editions, and safe retirement |

---

## Security Posture

`winpkg-ai` is designed for regulated enterprise environments:

- **Never upload installer binaries**: `Export-PackageCorpus.ps1` strips `.msi`, `.exe`, `.cab`, `.wim`, `.zip`, `.mst`, `.msp`, and oversized files locally while recording metadata in `inventory.csv`.
- **Scrub before LLM ingestion**: `Invoke-SecretScrub.ps1` redacts license keys, passwords, connection strings, bearer tokens, and optional internal UNC paths/FQDNs/RFC1918 IPs locally—and never writes raw secret values to its reports.
- **No third-party execution shims**: Sandbox `NT AUTHORITY\SYSTEM` execution uses a built-in one-shot Windows Scheduled Task rather than downloading external tools like PsExec.
- **Human-in-the-loop production gates**: AI-authored packages must pass ephemeral Sandbox tests, Pull Request code review, Authenticode signing, and Pilot-ring validation before broad MECM or Intune rollout.

See [SECURITY.md](SECURITY.md) and [docs/05-security-and-governance.md](docs/05-security-and-governance.md) for the full governance model.

---

## Roadmap

- **v0.1.1 (Current)**: Hardened release adding Pester v5 Discovery & full PostInstall/PostUninstall contract execution, offline Pester v5 sandbox staging, non-admin Tier 2 smoke execution, multi-line PEM & syntax-safe `REDACTED_*` secret scrubbing (`-CustomRulesPath`, `-InternalDomains`), WOW64-safe 64-bit registry + 4-part version normalization in MECM detection scripts (`-PackageRevision`, `-UninstallDisplayNamePattern`), and PSScriptAnalyzer + Pester v5 CI enforcement.
- **v0.2**: Intune `.intunewin` packaging wrapper, PSADT v4 scaffolding templates, and MSI property/ProductCode local metadata inspector (`WindowsInstaller.Installer` COM).
- **v0.3**: Optional Tier 3 GUI smoke adapters (FlaUI / Playwright examples), upgrade-from-previous-version matrix runner, and Hyper-V / Azure Dev Box ephemeral runner backends.

---

## Contributing & License

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) and our [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before opening a pull request.

This project is licensed under the **MIT License** — see [LICENSE](LICENSE) for details.
