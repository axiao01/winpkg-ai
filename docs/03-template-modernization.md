# 03 — Modernizing Monolithic Legacy Packaging Templates

Many enterprise packaging teams inherit a **5,000–15,000 line monolithic PowerShell template**—either a heavily customized PSADT v3 fork or a homegrown wrapper accumulated over a decade. Attempting to pass that entire file into an AI coding agent fails immediately: it consumes tens of thousands of tokens, invites hallucinations around dead helper functions, and tempts the agent to "refactor" shared core code it shouldn't touch.

This guide lays out a pragmatic two-stage strategy: **contain the monolith on Day 1**, then **migrate incrementally** to a slim, dual-platform (MECM + Intune) standard.

---

## Stage 1 (Day 1): Freeze the Core & Generate a Compact API Cheat Sheet

Do **not** ask an AI agent to modify or read your entire 10,000-line legacy template during day-to-day packaging.

1. **Run `Invoke-TemplateAstAudit.ps1`** across your scrubbed corpus.
   - Separate the template's functions into **Active** (actually called by packages) and **Unused/Dead** (often 60–80% of the file).
   - Identify **drifted copies** where packagers previously edited local copies of the template inside individual package folders.
2. **Isolate the legacy core as read-only**:
   - Store the canonical legacy template in a single version-controlled path (e.g., `templates/legacy/LegacyTemplate.ps1`).
   - Enforce in CI/PR rules and in `agents/skills/app-packager/SKILL.md` that package PRs **must never modify** the legacy core file.
3. **Distill a 1–2 page API Cheat Sheet**:
   - Use `agents/skills/corpus-researcher/SKILL.md` and `agents/templates/template-api-cheatsheet.md` to document **only the 5–15 active functions** (exact parameter names, defaults, return behavior, and one copy-paste example each).
   - Provide **only** this 1–2 page cheat sheet—never the 10k-line file—to your packaging agent. Context usage drops by >95% and script accuracy jumps dramatically.

---

## Stage 2 (Incremental): Migrate to PSADT v4 or a Slim `.psm1` Module

Once Day-1 guardrails are running, migrate packages opportunistically (whenever an application receives a version update or new security patch) rather than halting operations for a rewrite.

### Choosing Your Modern Target

| Option | Best Fit | Key Strengths |
| :--- | :--- | :--- |
| **PSADT v4 (PowerShell Module)** | Teams already familiar with PSADT or needing polished end-user deferral/close-apps UX | Clean module architecture (`PSAppDeployToolkit`), signed releases, `Start-ADTProcess` / `Start-ADTMsiProcess`, structured `Open-ADTSession` / `Close-ADTSession`, native Intune & MECM support, active open-source maintenance |
| **Slim Internal `.psm1` Module (<600 lines)** | Teams with strict silent-only deployments and minimal interactive UI needs | Zero third-party dependencies, 10–12 well-typed functions with Pester unit tests, fast startup in Windows PowerShell 5.1, easy for both humans and AI agents to read in full |

### Strangler-Fig Migration Pattern

1. Keep existing untouched packages on the frozen legacy template.
2. Route all **net-new applications** and **Tier-A-Simple version bumps** onto the modern target (PSADT v4 or slim `.psm1`).
3. Decommission legacy dead functions immediately in documentation so no new package ever re-introduces them.
4. Track migration percentage monthly via `Invoke-TemplateAstAudit.ps1`.

---

## MECM + Intune Win32 Dual-Platform Readiness

Modern packages should deploy identically through **MECM (ConfigMgr)** and **Microsoft Intune Win32 (`.intunewin`)** without maintaining two separate scripts:

1. **Standardized CLI entry points**:
   - Install: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Deploy-Application.ps1 -DeploymentType Install`
   - Uninstall: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Deploy-Application.ps1 -DeploymentType Uninstall`
2. **Relative payload resolution**: Always resolve installer files via `$PSScriptRoot` (e.g., `Join-Path $PSScriptRoot 'Files\setup.msi'`), never hardcoded UNC paths or assumed current working directories (Intune stages content under `C:\Windows\IMECache\...`, MECM under `C:\Windows\ccmcache\...`).
3. **Architecture awareness**: Intune's Management Extension runs 32-bit PowerShell by default unless `SysNative` is specified (`%SystemRoot%\SysNative\WindowsPowerShell\v1.0\powershell.exe`). Ensure scripts handle 64-bit registry/filesystem access cleanly or explicitly target 64-bit PowerShell.
4. **Standardized return codes**: Return `0` (success), `3010` (soft reboot required), `1641` (hard reboot), or `1618` (retry—another MSI in progress). Never swallow non-zero vendor exit codes.
5. **Local deterministic logging**: Write logs to a predictable machine-wide path such as `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\` (or `C:\Windows\Logs\Software\`) so both MECM troubleshooting and Intune "Collect diagnostics" pick them up automatically.

---

## Detection Strategy: Native Evidence + Deliberate Custom Registry Tattooing

A common enterprise debate is **native installer detection** vs. **custom registry tattooing** (writing a company-owned key like `HKLM:\SOFTWARE\Contoso\Packages\<AppName>`). The most resilient approach combines **both**:

| Check Type | What It Catches | Blind Spot If Used Alone |
| :--- | :--- | :--- |
| **Native Check** (MSI ProductCode, EXE file version, or native `Uninstall` key) | Proves the vendor software is actually installed on disk / registered with Windows | Misses custom enterprise config revisions (e.g., same MSI v2.4.0 repackaged with updated `.mst` or `settings.ini`), or breaks if a user manually installs the vanilla vendor MSI without enterprise config |
| **Custom Registry Tattoo** (`HKLM:\SOFTWARE\<Org>\Packages\<AppName>`) | Tracks exact `PackageRevision`, `Version`, `InstallDate`, and `DeploymentMethod`; makes MECM/Intune revision upgrades deterministic | Goes stale if a user or vendor auto-updater uninstalls/replaces the app outside your package's uninstall script |

### Recommended Best Practice
- **Write the tattoo last** during install (only after the vendor installer returns `0` or `3010` and post-install config succeeds), and **remove the tattoo** during uninstall.
- **Require BOTH in detection** (default behavior of `scripts/05-stage/New-MecmDetectionScript.ps1` with `-RequireAllChecks`):
  1. Native check passes (MSI ProductCode / file version >= target / Uninstall display name & version), **AND**
  2. Custom registry tattoo matches expected `Version` (and optional `PackageRevision`).
- If an app self-updates (e.g., browsers like Chrome/Edge), use `>=` version comparison on the native check and avoid pinning the tattoo to an exact minor build that self-updates will invalidate.

---

## Related Guides

- See [06 — Git Repository & Versioning Strategy](06-repo-and-versioning-strategy.md) for how to version your shared packaging framework (`SemVer`) independently from your application catalog and pin `frameworkVersion` per app without folder sprawl.
