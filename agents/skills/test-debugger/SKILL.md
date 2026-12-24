---
name: test-debugger
description: Log-driven self-healing workflow for diagnosing failed MSI, PSADT, PowerShell, Pester, and Windows Event Viewer runs from Windows Sandbox and producing minimal targeted fixes.
---

# Test Debugger Skill

Use this skill when `Invoke-SandboxTest.ps1` or `Package.Contract.Tests.ps1` reports a failure (`OverallPassed: false`) during Tier 1 (`NT AUTHORITY\SYSTEM`) or Tier 2 (non-admin standard user) testing.

## Inputs to Collect

Read these files from the sandbox output directory (`<OutputPath>\results\`):
1. `sandbox-results.json` — phase-by-phase exit codes, detection outputs, and Pester counts
2. `bootstrap-transcript.log` — end-to-end harness execution log
3. `install-system.log` and `uninstall-system.log` — stdout/stderr transcripts from `NT AUTHORITY\SYSTEM`
4. Vendor verbose MSI/EXE logs (e.g., `C:\Windows\Logs\Software\*.log`)
5. `pester-results.xml` — exact failing Tier 1 / Tier 2 assertions and Windows Application Event Log crash details

## Diagnostic Decision Tree

### 1. Analyze Exit Codes First
| Exit Code | Common Cause | Typical Fix |
| :--- | :--- | :--- |
| **`1603`** | Fatal MSI error: missing prerequisite, locked file, per-user default under `SYSTEM`, or invalid property | Search verbose MSI log for `Return value 3`. Check for `ALLUSERS=1`, missing VC++/.NET runtime, or invalid `TRANSFORMS=` path. |
| **`1619` / `1620`** | MSI file not found or path quoting broken | Resolve path with `Join-Path $PSScriptRoot 'Files\...'` and quote paths containing spaces. |
| **`1639`** | Invalid MSI command-line argument | Fix unescaped quotes or stray switches in `msiexec` arguments. |
| **`1605`** (Uninstall) | Product already uninstalled / wrong ProductCode | Verify `ProductCode` GUID; treat `1605` on uninstall as idempotent success if verified absent. |
| **`3010`** | Success, soft reboot required | Do **not** treat as failure; ensure `3010` is in `AllowedExitCodes` and propagated properly. |
| **Timeout / `-1`** | Installer popped a modal UI dialog in Session 0 | Add missing silent flags (`/qn /norestart`, `/S`, `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART`, `/quiet`). |

### 2. Detection Failures (`DetectionPostInstall.Detected == false` or `DetectionPostUninstall.Detected == true`)
- **Post-install false negative**:
  - Check 64-bit vs. 32-bit (`WOW6432Node`) registry hive mismatch.
  - Verify `DisplayVersion` formatting (`2.4.0.0` vs `2.4.0`) or file path (`Program Files` vs `Program Files (x86)`).
  - Confirm registry tattoo was actually written after the installer exited cleanly.
- **Post-uninstall false positive**:
  - Uninstall left behind the custom registry tattoo key or primary executable.
  - Ensure uninstall removes the registry tattoo and passes the exact MSI `ProductCode` or vendor silent uninstaller switch.

### 3. Tier 2 Non-Admin Runtime Smoke Failures
- **Process exits immediately or Event ID `1000` / `1026`**:
  - Check for missing runtime dependency (VC++ Redistributable, .NET Desktop Runtime, WebView2).
  - Check NTFS ACLs on config directories (`C:\ProgramData\<App>\`) — files created by `SYSTEM` may lack `Users: Read` or required `Modify` permission.
  - Check whether the app requires a per-user config seed that was mistakenly written to `HKCU` under `SYSTEM` (which writes to `.DEFAULT`, not the user's hive).

## Self-Healing Patch Protocol

1. **State the root cause explicitly** with the exact log file and line/error code proving it.
2. **Apply the smallest targeted fix** to the deployment script, detection script, or contract config (never edit a frozen legacy template core).
3. **Never weaken a test assertion** to hide a real packaging defect (e.g., do not remove a crash check or allow exit code `1603`).
4. **Re-validate AST syntax** (`Parser::ParseFile`) and re-run `Invoke-SandboxTest.ps1` in a fresh Windows Sandbox session.
5. Repeat up to 3 iterations; if still failing (e.g., broken vendor installer or missing enterprise prerequisite package), stop and escalate to the packaging engineer with a concise root-cause report and exact log excerpts.
