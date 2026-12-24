# Template API Cheat Sheet — `<LegacyTemplateName>`

> **Purpose**: Compact 1–2 page reference distilled from `audit-report.json` for AI packaging agents and engineers.
> **Rule**: Treat `<LegacyTemplateName>` as **READ-ONLY**. Only call the **Active** functions listed below.

- **Canonical Template Path**: `<path/to/LegacyTemplate.ps1>`
- **Reference SHA-256**: `<sha256-from-audit-report>`
- **Active Functions**: `<N>` of `<Total>` defined (`<M>` unused functions intentionally excluded)
- **Last Audited**: `<YYYY-MM-DD>`

---

## Standard Conventions

- **Log Directory**: `C:\Windows\Logs\Software\` (or `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\`)
- **Registry Tattoo Base Path**: `HKLM:\SOFTWARE\<Org>\Packages\<AppName>`
- **Allowed Success Exit Codes**: `0` (Success), `3010` (Soft Reboot Required)
- **Payload Path Resolution**: Always use `Join-Path -Path $PSScriptRoot -ChildPath 'Files\<installer>'`

---

## Active Functions Reference

### 1. `<FunctionName-1>` (e.g., `Write-PkgLog`)
- **Purpose**: `<One-line description>`
- **Signature**: `<FunctionName-1> -Message <string> [-Level 'INFO'|'WARN'|'ERROR'] [-LogPath <string>]`
- **Returns**: `void`
- **Example**:
  ```powershell
  Write-PkgLog -Message 'Starting SampleApp installation' -Level 'INFO'
  ```

### 2. `<FunctionName-2>` (e.g., `Invoke-MsiInstall`)
- **Purpose**: `<One-line description>`
- **Signature**: `<FunctionName-2> -MsiPath <string> [-Arguments <string>] [-TransformPath <string>] [-LogPath <string>]`
- **Returns**: `[int]` vendor exit code (`0`, `3010`, etc.)
- **Example**:
  ```powershell
  $code = Invoke-MsiInstall -MsiPath (Join-Path $PSScriptRoot 'Files\setup.msi') -Arguments 'ALLUSERS=1 /qn /norestart'
  ```

### 3. `<FunctionName-3>` (e.g., `Invoke-ExeInstall`)
- **Purpose**: `<One-line description>`
- **Signature**: `<FunctionName-3> -FilePath <string> [-Arguments <string>] [-ValidExitCodes <int[]>]`
- **Returns**: `[int]` vendor exit code
- **Example**:
  ```powershell
  $code = Invoke-ExeInstall -FilePath (Join-Path $PSScriptRoot 'Files\installer.exe') -Arguments '/S /NORESTART'
  ```

### 4. `<FunctionName-4>` (e.g., `Set-AppRegistryTattoo`)
- **Purpose**: `<One-line description>`
- **Signature**: `<FunctionName-4> -Path <string> -Version <string> [-PackageRevision <string>]`
- **Returns**: `void`

### 5. `<FunctionName-5>` (e.g., `Remove-AppRegistryTattoo`)
- **Purpose**: `<One-line description>`
- **Signature**: `<FunctionName-5> -Path <string>`
- **Returns**: `void`

---

## Minimal Copy-Paste Skeleton

```powershell
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Uninstall')]
    [string]$DeploymentType = 'Install'
)

. (Join-Path -Path $PSScriptRoot -ChildPath '..\..\LegacyTemplate.ps1')

$AppName = '<AppName>'
$AppVersion = '<Version>'
$TattooPath = "HKLM:\SOFTWARE\<Org>\Packages\$AppName"

if ($DeploymentType -eq 'Install') {
    Write-PkgLog -Message "Installing $AppName $AppVersion"
    $exitCode = Invoke-MsiInstall -MsiPath (Join-Path $PSScriptRoot 'Files\setup.msi') -Arguments 'ALLUSERS=1 /qn /norestart'
    if ($exitCode -notin @(0, 3010)) { exit $exitCode }
    Set-AppRegistryTattoo -Path $TattooPath -Version $AppVersion -PackageRevision '1.0'
    exit $exitCode
}
else {
    Write-PkgLog -Message "Uninstalling $AppName $AppVersion"
    $exitCode = Invoke-MsiInstall -MsiPath '{PRODUCT-CODE-GUID}' -Uninstall -Arguments '/qn /norestart'
    Remove-AppRegistryTattoo -Path $TattooPath
    exit $exitCode
}
```

---

## Do Not Use (Deprecated / Dead Functions)

The following functions exist in the legacy template with **0 active callers** and must **never** be used in new or updated packages:
- `<DeadFunction-1>`
- `<DeadFunction-2>`
- `<DeadFunction-3>`
