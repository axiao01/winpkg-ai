# Changelog

All notable changes to `winpkg-ai` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **Auto-Generated Package Catalog Script (`scripts/05-stage/New-PackageCatalog.ps1`)**:
  - Pure PowerShell (Windows PowerShell 5.1 & PowerShell 7+, zero external dependencies) generator that parses per-app `manifest.yaml` files and emits a sorted, clickable Markdown `CATALOG.md` with summary metrics (total apps, active vs. deprecated counts, MECM/Intune coverage).
- **Enterprise Monorepo Blueprint (`examples/org-monorepo-blueprint/`)**:
  - Copy-paste-ready mini `vendor-app-packages` example featuring `CODEOWNERS`, auto-generated `CATALOG.md`, and 3 sample applications (`7-zip/7-zip`, `adobe/acrobat-reader`, `sap/sap-gui`) demonstrating `manifest.yaml` App Identity Cards, framework version pinning, dual-platform vs. MECM-only targets, and deprecation metadata.
- **Verification Coverage (`tests/Run-ToolkitVerification.ps1`)**:
  - Added automated assertions verifying `New-PackageCatalog.ps1` against `examples/org-monorepo-blueprint/packages` (and blueprint root auto-detection), blueprint `CATALOG.md` freshness, and optional local `PSScriptAnalyzer` validation.

### Changed
- **Expanded Enterprise Architecture Playbooks (`docs/06-repo-and-versioning-strategy.md`, `docs/03-template-modernization.md`, `README.md`)**:
  - Documented the recommended 2–3 repo GitHub org layout (`packaging-framework`, `vendor-app-packages`, optional `restricted-app-packages`, in-house apps with dev teams), scaling one shared vendor-app repo to 500+ apps, auto-generated `CATALOG.md`, standard 6-file per-app folder layout, `manifest.yaml` App Identity Card, side-by-side editions/versions, and safe `deprecated` -> `archive/` retirement.
  - Added the **3-Layer Shared Library Abstraction Strategy** (PSADT v4 base engine, thin internal company `.psm1` module, per-app wrapper), the **Rule of 3** anti-bloat principle, and mandatory framework pinning + CI build-time bundling operational rules.

## [0.1.1] - 2026-12-25

### Fixed
- **Pester v5 Discovery & Contract Execution (`scripts/04-test/pester/Package.Contract.Tests.ps1`)**:
  - Loaded contract and sandbox result metadata in `BeforeDiscovery` (as well as `BeforeAll`) so `-Skip:` conditions evaluate accurately during Pester v5 Discovery instead of skipping contract tests.
  - Added 4-part `ConvertTo-NormalizedVersion` normalization (supporting 1/2/3/4-part versions and comma-separated Win32 versions such as `"2, 4, 0, 0"`).
  - Enforced Windows Service `StartType` assertions (including `AutomaticDelayedStart`).
  - Validated `.lnk` shortcut `TargetPath` existence via `WScript.Shell`.
  - Split `CliCheckArguments` into an argument array instead of passing a single combined string.
  - Separated `STDOUT` and `STDERR` during detection script verification.
- **Windows Sandbox Harness (`scripts/04-test/Invoke-SandboxTest.ps1`)**:
  - Wrote intermediate `C:\TestOutput\sandbox-results.json` prior to PostInstall Pester execution, updated it after Uninstall, and finalized it in `finally` with `CompletedAtUtc`.
  - Added PostUninstall Pester contract execution (`-Phase PostUninstall`) after Step 4 uninstall.
  - Separated `STDERR` from `STDOUT` in `Invoke-DetectionCheck` using `[System.Diagnostics.Process]` so errors or warnings on `STDERR` fail detection rather than producing false positives.
  - Improved Scheduled Task polling with `Get-ScheduledTaskInfo` fast-fail crash detection and explicit diagnostics for immediate reboot exit codes (`1641`).
  - Inspected `OverallPassed` from `sandbox-results.json` on the host runner, exited non-zero on failure for CI, and cleanly terminated lingering Windows Sandbox processes.
- **AST Template Auditor (`scripts/03-analyze/Invoke-TemplateAstAudit.ps1`)**:
  - Renamed unapproved verb `Ensure-PackageEntry` to `Initialize-PackageEntry`.
  - Added a rendered `ParseErrors` Markdown table in `audit-report.md` when parse errors occur.

### Added
- **Offline Pester v5 Staging & Non-Admin Tier 2 Execution (`scripts/04-test/Invoke-SandboxTest.ps1`)**:
  - Added `-PesterModulePath` (with automatic local Pester v5 detection) to stage Pester v5 offline into `C:\Harness\Modules\Pester` and fail explicitly when contract tests are requested without Pester v5.
  - Executed Tier 2 runtime smoke checks under a temporary non-admin local standard user (`WinPkgSmokeUser`) with guaranteed cleanup.
- **Hardened Secret Scrubbing (`scripts/02-scrub/Invoke-SecretScrub.ps1`)**:
  - Added full multi-line PEM private key block redaction (headers, footers, metadata, and all Base64 body lines).
  - Switched placeholders from `<REDACTED:...>` to syntax-safe `REDACTED_*` tokens so scrubbed PowerShell, XML, and `.cmd`/`.bat` files remain syntactically valid.
  - Precompiled `[regex]` objects once per rule outside the file/line loop.
  - Added `-CustomRulesPath` and `-InternalDomains` parameters.
  - Added rules for `ConvertTo-SecureString -AsPlainText`, unquoted mid-line MSI/CLI password and key switches (`PASSWORD=...`, `PIDKEY=...`, `sc.exe ... password= ...`), Azure Storage `AccountKey=...`, SAS `sig=...`, `Authorization: Basic`, and XML secret elements while avoiding false positives on safe variable references such as `"$env:SVC_PASS"`.
  - Emitted UTF-8 with BOM for `.ps1`/`.psm1`/`.psd1` files for Windows PowerShell 5.1 compatibility.
- **WOW64-Safe MECM/Intune Detection Generator (`scripts/05-stage/New-MecmDetectionScript.ps1`)**:
  - Added 4-part `ConvertTo-NormalizedVersion` comparison supporting comma-separated Win32 versions.
  - Used `[Microsoft.Win32.RegistryKey]::OpenBaseKey` with explicit `Registry64` and `Registry32` views so 32-bit Intune/MECM hosts accurately inspect 64-bit Uninstall keys and 64-bit registry tattoos.
  - Added `-PackageRevision` (with `-RegistryTattooRevisionName`) and `-UninstallDisplayNamePattern` wildcard matching.
- **CI Hardening & Open-Source Polish**:
  - Added `.PSScriptAnalyzerSettings.psd1` and a dedicated PSScriptAnalyzer GitHub Actions CI job.
  - Enforced real Pester v5 execution of `Package.Contract.Tests.ps1` across both Windows PowerShell 5.1 and PowerShell 7+ in CI via `tests/Run-ToolkitVerification.ps1 -RequirePester`.
  - Added `CHANGELOG.md`, issue templates, and a pull request template.

## [0.1.0] - 2026-12-24

### Added
- Initial open-source release of `winpkg-ai`:
  - `scripts/01-extract/Export-PackageCorpus.ps1` for lightweight script extraction and binary inventorying (`inventory.csv`).
  - `scripts/02-scrub/Invoke-SecretScrub.ps1` for local secret and internal host redaction with leak-free reports.
  - `scripts/03-analyze/Invoke-TemplateAstAudit.ps1` for PowerShell AST dead-code, template drift, registry, and readiness-tier auditing.
  - `scripts/04-test/Invoke-SandboxTest.ps1`, `sandbox-runner.wsb`, and `Package.Contract.Tests.ps1` for ephemeral Windows Sandbox testing under `NT AUTHORITY\SYSTEM`.
  - `scripts/05-stage/New-MecmDetectionScript.ps1` for standardized native + custom registry tattoo detection scripts.
  - Agent-agnostic skills (`corpus-researcher`, `app-packager`, `test-debugger`), API cheat-sheet template, 6 modernization playbooks, synthetic demo corpus, and automated CI verification.
