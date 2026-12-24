# 04 — Three-Tier Automated Packaging Testing Strategy

Packaging defects rarely show up when a packager double-clicks a script as a local administrator. They surface in production when MECM or Intune executes under **`NT AUTHORITY\SYSTEM`** in Session 0, or when a **non-admin standard user** launches the application for the first time and hits missing permissions, broken shortcuts, or crashed DLLs.

`winpkg-ai` defines a **3-tier automated testing model** designed to run inside disposable environments (Windows Sandbox via `scripts/04-test/Invoke-SandboxTest.ps1`, Hyper-V checkpoints, or ephemeral CI VMs).

---

## Tier Overview

| Tier | Scope | Execution Context | Applies To | Typical Runtime |
| :--- | :--- | :--- | :--- | :--- |
| **Tier 1: Deployment Contract** | Install, detection, artifacts, upgrade, uninstall | `NT AUTHORITY\SYSTEM` (Session 0) | **100% of packages** | 1–3 minutes |
| **Tier 2: Non-Admin Runtime Smoke** | Launch stability, Event Log crash check, CLI/config health | Standard non-admin user | **All desktop GUI & CLI apps** | 30–60 seconds |
| **Tier 3: GUI Functional** | Real UI workflows (FlaUI / Playwright) | Interactive desktop session | **Business-critical Tier-0/1 apps only** | 2–5 minutes |

---

## Tier 1: Deployment Contract (Mandatory for Every Package)

Executed under `NT AUTHORITY\SYSTEM` using a built-in one-shot Windows Scheduled Task (`Invoke-SandboxTest.ps1` — no third-party PsExec download required). Validated by `scripts/04-test/pester/Package.Contract.Tests.ps1`:

1. **Silent Install Contract**:
   - Runs the install command non-interactively under `NT AUTHORITY\SYSTEM`.
   - Asserts exit code is in allowed success set (`0` or `3010`).
   - Asserts process finishes within timeout (no hidden modal dialog hanging Session 0).
2. **File, Service & Shortcut Verification**:
   - Verifies expected executables/DLLs exist at target paths and meet minimum `[version]`.
   - Verifies expected Windows Services exist with required `StartType` / `Status`.
   - Verifies expected Start Menu / Desktop shortcuts exist and point to valid targets.
3. **Custom Registry Tattoo Verification**:
   - Confirms enterprise tattoo key exists under `HKLM:\SOFTWARE\<Org>\Packages\<AppName>` with expected `Version`, `PackageRevision`, and metadata.
4. **MECM / Intune Detection Compliance**:
   - Runs the generated `Detect-<App>.ps1` script.
   - Asserts exit code is `0` AND `STDOUT` is non-empty.
5. **Upgrade & Clean Uninstall Contract**:
   - *(When testing an upgrade)* Installs N-1 version first, upgrades to N, verifies detection passes and no duplicate Uninstall entries remain.
   - Runs uninstall command under `NT AUTHORITY\SYSTEM`, asserts exit code `0`/`3010`.
   - Confirms primary install files and custom registry tattoo are removed.
   - Re-runs `Detect-<App>.ps1` and asserts exit code `0` with **empty** `STDOUT` (no false-positive detection after removal).

---

## Tier 2: Non-Admin Runtime Smoke (All User-Facing & CLI Apps)

Many `SYSTEM`-installed packages pass Tier 1 yet fail immediately for standard users due to overly restrictive NTFS ACLs, broken per-user config initialization, missing VC++ runtimes, or `HKCU` assumptions.

Tier 2 runs **after Tier 1 install passes and before Tier 1 uninstall**, executing as a **standard non-admin user** (or the non-elevated interactive sandbox account):

1. **Process Launch & Stability Window**:
   - Launches the target application executable (or CLI binary).
   - Waits for a configurable stability window (e.g., 5–10 seconds) and asserts the process does not immediately terminate with an unhandled error.
   - Closes the application gracefully (or stops the test process cleanly).
2. **Windows Application Event Log Crash Check**:
   - Queries `Get-WinEvent` on the `Application` log for events created after the test start timestamp:
     - `Event ID 1000` (`Application Error`)
     - `Event ID 1001` (`Windows Error Reporting`)
     - `Event ID 1026` (`.NET Runtime` unhandled exception)
   - Fails the test if any crash event references the application executable name.
3. **CLI / Config Verification**:
   - For CLI tools: runs a benign verification command (e.g., `--version` or `--help`) and verifies exit code `0` and expected version output.
   - For config-driven apps: confirms enterprise configuration files (`.ini`, `.json`, `.xml`, registry policies) are readable by standard users and contain expected non-secret settings.

---

## Tier 3: GUI Functional Testing (Selective — Business-Critical Apps Only)

End-to-end GUI automation is valuable for high-risk applications (ERP clients, clinical/financial desktop apps, custom Electron portals), **but brittle and expensive to maintain across a 500-app portfolio**.

### Recommended Frameworks
- **Win32 / WPF / WinForms**: **[FlaUI](https://github.com/FlaUI/FlaUI)** (C# / PowerShell wrapper over Microsoft UI Automation). Drives native menus, dialogs, and accessibility trees cleanly without fragile pixel-coordinate clicking.
- **Electron / WebView2 / Chromium Embedded**: **[Playwright](https://playwright.dev/)** attached via remote debugging port or Electron launch API. Reliable DOM selectors and built-in auto-wait.

### Decision Criteria: When to Invest in Tier 3
Only add Tier 3 GUI tests when **two or more** of these apply:
1. A broken update impacts >500 employees or revenue/safety-critical operations.
2. The app depends on custom plugins, COM add-ins, or embedded authentication views that Tier 2 launch checks cannot exercise.
3. The app updates frequently (monthly or faster), amortizing the cost of maintaining UI selectors.

For standard utilities (7-Zip, Notepad++, PuTTY, PDF readers, standard vendor MSIs), **Tier 1 + Tier 2 provide >95% defect detection at a fraction of the maintenance cost**.

---

## Self-Healing Loop with `test-debugger`

When Tier 1 or Tier 2 fails inside Windows Sandbox:
1. The harness collects `sandbox-results.json`, MSI verbose logs (`/l*v`), script transcripts, and Application Event Log excerpts into the host output folder.
2. Feed those logs to `agents/skills/test-debugger/SKILL.md`.
3. The agent diagnoses the root cause (e.g., wrong silent flag, missing `ALLUSERS=1`, `HKCU` write under `SYSTEM`, missing runtime dependency), proposes a targeted script fix, and re-runs `Invoke-SandboxTest.ps1` in a brand-new ephemeral sandbox until all checks pass.
