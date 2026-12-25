# 01 — Enterprise Modernization Roadmap

Modernizing a mature Windows application packaging estate (hundreds or thousands of MECM / ConfigMgr and Intune packages) works best as a **five-phase incremental program**. Trying to rewrite every legacy package from scratch in a single "big bang" stalls under operational load. Instead, combine deterministic PowerShell automation with guardrailed AI agents so each phase delivers immediate value while lowering risk.

---

## Phase Overview

| Phase | Objective | Primary Tooling / Skills | Exit Criteria |
| :--- | :--- | :--- | :--- |
| **Phase 1: Discovery & Extraction** | Inventory legacy package share safely without moving large binaries | `scripts/01-extract/Export-PackageCorpus.ps1`, `scripts/02-scrub/Invoke-SecretScrub.ps1` | Lightweight, secret-scrubbed corpus + `inventory.csv` + clean `redaction-report.md` |
| **Phase 2: AST Audit & AI Research** | Measure real template usage, dead code, drift, and automation readiness | `scripts/03-analyze/Invoke-TemplateAstAudit.ps1`, `agents/skills/corpus-researcher/SKILL.md` | Dead-Code Matrix, Template Drift Report, Readiness Tier list, 1–2 page Template API Cheat Sheet |
| **Phase 3: Guardrailed AI Packaging** | Standardize new & updated packages using strict templates and cheat sheets | `agents/skills/app-packager/SKILL.md`, `scripts/05-stage/New-MecmDetectionScript.ps1` | Version-controlled install/uninstall scripts, native + tattoo detection scripts, Pester contracts |
| **Phase 4: Tiered Ephemeral Testing** | Prove every package under `NT AUTHORITY\SYSTEM` and standard user contexts | `scripts/04-test/Invoke-SandboxTest.ps1`, `Package.Contract.Tests.ps1`, `agents/skills/test-debugger/SKILL.md` | Automated Tier 1 & Tier 2 pass logs in disposable Windows Sandbox / ephemeral VMs |
| **Phase 5: Signing & Pilot Rollout** | Enforce governance, Authenticode signing, and ring-based MECM/Intune deployment | CI/CD signing pipeline, MECM Pilot Collections / Intune Rings | Signed artifacts merged via PR, zero-incident Pilot ring soak, phased production rollout |

---

## Phase 1: Discovery & Extraction (Weeks 1–2)

Most enterprises store application packages on a central SMB share (`\\sccm-source\Apps\`) mixing small PowerShell scripts with multi-gigabyte `.msi`, `.exe`, `.wim`, and `.cab` payloads.

1. **Extract scripts only**: Run `Export-PackageCorpus.ps1` locally against a read-only snapshot or mirror of the package share. This produces a compact text-only directory tree plus `inventory.csv` cataloging every installer binary by package, extension, size, and inferred type.
2. **Scrub secrets locally**: Run `Invoke-SecretScrub.ps1 -RedactInternalHosts` on the extracted corpus before any AI coding agent touches the files.
3. **Audit redactions**: Review `redaction-report.md` to confirm product keys, embedded passwords, connection strings, tokens, and internal UNC paths/FQDNs were replaced cleanly with syntax-safe `REDACTED_*` tokens. Pass `-CustomRulesPath` and `-InternalDomains` for organization-specific credential patterns and internal domain suffixes.

> **Key Outcome**: You now have a portable, safe, megabyte-scale representation of your entire packaging estate that can be inspected programmatically and by AI agents without touching vendor binaries or secrets.

---

## Phase 2: AST Audit & AI Research (Weeks 2–4)

Before writing a single AI-generated package, establish ground truth using deterministic PowerShell AST parsing rather than guesswork.

1. **Run `Invoke-TemplateAstAudit.ps1`** against your scrubbed corpus and primary legacy template (`LegacyTemplate.ps1`, `AppDeployToolkitMain.ps1`, etc.).
2. **Identify dead code**: It is common to discover that 60–80% of functions in a decade-old 10k-line template have zero callers across the active estate (Windows 7 helpers, IE zone hacks, Flash/Silverlight utilities).
3. **Quantify template drift**: SHA-256 comparison immediately flags packages whose packagers hand-edited a local copy of the template.
4. **Stratify the portfolio by Automation Readiness Tier**:
   - **Tier-A-Simple (Quick Wins)**: Single standard MSI or well-behaved silent EXE with zero template drift. Target these first for AI-assisted modernization.
   - **Tier-B-Moderate**: Installers with transforms (`.mst`), config files, or light pre/post actions. Good candidates for AI authoring with packager review.
   - **Tier-C-Complex**: Chained installers, HKCU/Active Setup user-profile hooks, COM/driver registrations, or heavily drifted wrappers. Keep under senior packager lead until Phases 3–4 mature.
5. **Distill the Template API Cheat Sheet**: Run the `corpus-researcher` skill against the AST report and a sample of scrubbed packages to populate `agents/templates/template-api-cheatsheet.md`.

---

## Phase 3: Guardrailed AI Packaging (Weeks 4–8)

Move package authoring into Git with clear guardrails:

1. **Freeze the legacy core**: If you cannot migrate off a monolithic template on Day 1, treat the legacy core file as strictly read-only and give the `app-packager` skill **only** the 1–2 page API Cheat Sheet.
2. **Adopt a modern target for net-new & updated apps**: Standardize on **PSADT v4** or a slim, versioned internal `.psm1` module designed for both MECM and Intune Win32 (see [03-template-modernization.md](03-template-modernization.md)).
3. **Generate detection deterministically**: Use `New-MecmDetectionScript.ps1` to combine native installer evidence (MSI ProductCode, executable version, Uninstall key) with your company's custom registry tattoo key.
4. **Pair every package with a Pester contract**: Require a declarative JSON contract describing expected exit codes, installed binaries, services, registry tattoos, and smoke-test targets.

---

## Phase 4: Tiered Ephemeral Testing (Weeks 6–10)

Eliminate "works on my admin machine" defects by testing in clean, disposable environments:

1. **Tier 1 (Every Package)**: Boot Windows Sandbox via `Invoke-SandboxTest.ps1`, install via a one-shot Scheduled Task running as `NT AUTHORITY\SYSTEM`, verify MECM detection compliance, check files/services/registry tattoo, run uninstall as `SYSTEM`, and confirm clean removal.
2. **Tier 2 (Every Interactive/CLI App)**: Launch the application as a non-admin standard user, hold for a stability window, inspect the Windows Application Event Log for crashes (`Event ID 1000/1001/1026`), and verify basic CLI/config health.
3. **Self-healing debug loop**: When a test fails, feed the structured logs (`sandbox-results.json`, MSI verbose log, Event Log excerpt) to the `test-debugger` skill to diagnose silent switch issues, Session 0 context errors, or missing prerequisites, then re-run cleanly.
4. **Tier 3 (Business-Critical Apps Only)**: Reserve FlaUI (Win32/WPF) or Playwright (Electron/WebView2) GUI automation for high-impact line-of-business apps where runtime regressions are expensive (see [04-testing-strategy.md](04-testing-strategy.md)).

---

## Phase 5: Signing & MECM / Intune Pilot Rollout (Ongoing)

Never allow an AI agent to publish directly to endpoints:

1. **Pull Request gate**: Every package change lands via PR with diff review, AST syntax validation, secret-scan check, and attached Tier 1/2 sandbox test evidence.
2. **CI Authenticode signing**: A locked-down build step signs all `.ps1` deployment and detection scripts using your enterprise code-signing certificate (HSM / Azure Trusted Signing / internal PKI).
3. **Ring-based promotion**:
   - **Ring 0 / MECM Pilot Collection**: Packaging & IT engineering devices (automated staging, human approval to promote).
   - **Ring 1 / Early Adopters**: Cross-functional volunteer cohort (24–72 hour telemetry soak checking install success rate and crash telemetry).
   - **Ring 2 / Broad Production**: Phased waves with automated rollback criteria.
