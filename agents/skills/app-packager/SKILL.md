---
name: app-packager
description: Guardrailed enterprise Windows application packaging skill that inspects vetted installer metadata and generates standardized install/uninstall scripts, custom registry tattoos, MECM/Intune detection scripts, and Pester v5 contract tests.
---

# App Packager Skill

Use this skill to author or modernize an enterprise Windows application package for **MECM (ConfigMgr)** and **Microsoft Intune Win32**.

## Hard Guardrails (Never Violate)

1. **Never download vendor binaries** from the internet. Work strictly from local vetted binaries and metadata provided by the engineer (e.g., `inventory.csv`, MSI property summary, vendor silent-install docs).
2. **Treat any legacy template core as strictly READ-ONLY**. Never edit `LegacyTemplate.ps1` or `AppDeployToolkitMain.ps1` inside a package PR. Use only the functions documented in the compact **Template API Cheat Sheet** (or target **PSADT v4** / slim `.psm1` module when configured).
3. **Never embed secrets or internal server credentials** in scripts. Use placeholder parameters or enterprise injection mechanisms.
4. **PowerShell 5.1 & 7+ compatibility**: Every generated `.ps1` script must parse cleanly and run on Windows PowerShell 5.1 (`powershell.exe`) as well as PowerShell 7+.
5. **Dual-platform MECM + Intune readiness**:
   - Resolve all payload paths relative to `$PSScriptRoot` (e.g. `Join-Path -Path $PSScriptRoot -ChildPath 'Files\setup.msi'`).
   - Support `-DeploymentType` (`Install`, `Uninstall`) cleanly.
   - Propagate exit codes (`0`, `3010`, `1641`, `1618`, or non-zero failure codes) without swallowing errors.
   - Design for `NT AUTHORITY\SYSTEM` (Session 0): never rely on interactive prompts or `HKCU` writes during machine-context install unless explicitly using an approved per-user mechanism.

## Inputs Checklist

Confirm you have the following before generating files:
- Application name, vendor, and exact target version
- Installer file name(s) and type (`MSI`, `MSI+MST`, `EXE`, `MSIX`) from `inventory.csv`
- Verified MSI `ProductCode` (if MSI) or native Uninstall `DisplayName` / primary binary path + version
- Confirmed silent install and silent uninstall switches
- Target template mode: **Frozen Legacy Template** (using the 1–2 page API Cheat Sheet) OR **Modern PSADT v4 / Slim Module**
- Organization registry tattoo base path (e.g., `HKLM:\SOFTWARE\<Org>\Packages\<AppName>`)

## Step-by-Step Procedure

### Step 1: Author the Deployment Script (`Deploy-<AppName>.ps1`)
- Include comment-based help and `[CmdletBinding()]` with `[ValidateSet('Install', 'Uninstall')][string]$DeploymentType = 'Install'`.
- Log start, parameters (never secrets), installer exit code, and completion.
- **Install flow**:
  1. Resolve payload under `$PSScriptRoot\Files\`.
  2. Invoke vendor installer silently with verbose logging to a standard local log folder (e.g., `C:\Windows\Logs\Software\` or `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\`).
  3. Validate exit code is in allowed success set (`0`, `3010`); fail fast on unexpected exit codes.
  4. Apply any required enterprise machine-wide config files or `HKLM` settings.
  5. Write custom registry tattoo **last** (only after install + config succeed): `Version`, `PackageRevision`, `InstallDate`, `InstalledBy`.
  6. Exit with the installer's success code (`0` or `3010`).
- **Uninstall flow**:
  1. Run vendor silent uninstall (by MSI ProductCode or vendor uninstaller).
  2. Validate exit code (`0`, `3010`, or `1605` already-uninstalled treated cleanly as `0`).
  3. Remove custom registry tattoo and enterprise config leftovers.
  4. Exit cleanly.

### Step 2: Generate the Standardized MECM / Intune Detection Script
Run `scripts/05-stage/New-MecmDetectionScript.ps1` combining **native evidence** (MSI `ProductCode`, `FilePath` + `MinFileVersion`, or `UninstallDisplayName`) with the **custom registry tattoo**:

```powershell
.\scripts\05-stage\New-MecmDetectionScript.ps1 `
    -AppName "<AppName>" `
    -AppVersion "<Version>" `
    -ProductCode "<ProductCode-If-MSI>" `
    -FilePath "<PrimaryExePath-If-Known>" `
    -RegistryTattooPath "HKLM:\SOFTWARE\<Org>\Packages\<AppName>" `
    -RequireAllChecks:$true `
    -OutputPath ".\Detect-<AppName>.ps1"
```

### Step 3: Author the Pester v5 Contract Configuration (`test-config.json`)
Create a `test-config.json` matching `scripts/04-test/pester/Package.Contract.Tests.ps1`:
- `AllowedExitCodes`: `[0, 3010]`
- `ExpectedFiles` (with `MinVersion` where applicable)
- `ExpectedServices` / `ExpectedShortcuts` (if applicable)
- `RegistryTattoo` path and expected `Version`
- `DetectionScriptPath`: `C:\Harness\Detect-Application.ps1`
- `SmokeTest` block (for GUI/CLI apps): `ExecutablePath`, `StabilitySeconds`, optional `CliCheckArguments` and `ConfigFilePath`

### Step 4: Validate Locally Before Handing Off to Sandbox
1. Parse every generated `.ps1` file with `[System.Management.Automation.Language.Parser]::ParseFile` and assert zero parse errors.
2. Run `scripts/04-test/Invoke-SandboxTest.ps1 -GenerateOnly` to verify the sandbox manifest and harness bundle build cleanly, then execute in Windows Sandbox (or hand off to the test runner).
3. If sandbox verification fails, switch to `agents/skills/test-debugger/SKILL.md`.
