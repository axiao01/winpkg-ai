<#
.SYNOPSIS
    Generates a standardized MECM / Intune PowerShell detection script.

.DESCRIPTION
    Emits a standalone, Windows PowerShell 5.1 and PowerShell 7+ compatible detection script
    following the MECM / Intune Win32 detection contract:
      - Outputs a single line ("Detected: <AppName> <AppVersion>") to STDOUT and exits 0
        ONLY when all configured checks pass (or any check when -RequireAllChecks:$false).
      - Outputs nothing to STDOUT and exits 0 when not detected.

    Uses [Microsoft.Win32.RegistryKey]::OpenBaseKey with explicit Registry64 and Registry32
    views so 32-bit MECM/Intune PowerShell hosts accurately read 64-bit Uninstall keys and
    64-bit custom registry tattoos without WOW64 redirection bugs, and normalizes 1/2/3/4-part
    and comma-separated Win32 versions accurately.

.PARAMETER AppName
    Logical application name included in detection comments and STDOUT output.

.PARAMETER AppVersion
    Target minimum version string (e.g. '2.4.0').

.PARAMETER ProductCode
    Optional MSI ProductCode GUID (e.g. '{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}').
    Checks both 64-bit (Registry64) and 32-bit (Registry32) Uninstall registry hives.

.PARAMETER UninstallDisplayName
    Optional native Uninstall registry DisplayName (exact case-insensitive match) to check
    across 64-bit and 32-bit Uninstall hives, verifying DisplayVersion >= AppVersion.

.PARAMETER UninstallDisplayNamePattern
    Optional native Uninstall registry DisplayName wildcard pattern (matched with -ilike,
    e.g. 'SampleApp*') to check across 64-bit and 32-bit Uninstall hives, verifying
    DisplayVersion >= AppVersion.

.PARAMETER FilePath
    Optional path to an installed executable or DLL to verify existence and version.

.PARAMETER MinFileVersion
    Optional minimum file version for -FilePath. Defaults to -AppVersion when omitted.

.PARAMETER RegistryTattooPath
    Optional custom enterprise registry tattoo path (e.g. 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp').

.PARAMETER RegistryTattooVersionName
    Registry value name storing the version under -RegistryTattooPath (default: 'Version').

.PARAMETER PackageRevision
    Optional expected package revision value to verify under -RegistryTattooPath alongside the
    version value (requires -RegistryTattooPath).

.PARAMETER RegistryTattooRevisionName
    Registry value name storing the package revision under -RegistryTattooPath
    (default: 'PackageRevision').

.PARAMETER RequireAllChecks
    When $true (default), ALL specified checks (e.g. native check AND custom registry tattoo)
    must succeed for the app to be reported as detected. Set to $false to allow ANY configured
    check to satisfy detection.

.PARAMETER OutputPath
    Optional file path where the generated .ps1 script will be written. If omitted, the
    generated script text is returned directly to the pipeline.

.EXAMPLE
    .\New-MecmDetectionScript.ps1 -AppName 'SampleApp-MSI' -AppVersion '2.4.0' `
        -ProductCode '{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}' `
        -RegistryTattooPath 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp-MSI' `
        -PackageRevision '1.0' `
        -OutputPath .\Detect-SampleAppMSI.ps1

.EXAMPLE
    .\New-MecmDetectionScript.ps1 -AppName 'SampleApp-EXE' -AppVersion '1.8.2' `
        -UninstallDisplayNamePattern 'SampleApp*' `
        -FilePath 'C:\Program Files\SampleApp\app.exe'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$AppName,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$AppVersion,

    [Parameter(Mandatory = $false)]
    [string]$ProductCode,

    [Parameter(Mandatory = $false)]
    [string]$UninstallDisplayName,

    [Parameter(Mandatory = $false)]
    [string]$UninstallDisplayNamePattern,

    [Parameter(Mandatory = $false)]
    [string]$FilePath,

    [Parameter(Mandatory = $false)]
    [string]$MinFileVersion,

    [Parameter(Mandatory = $false)]
    [string]$RegistryTattooPath,

    [Parameter(Mandatory = $false)]
    [string]$RegistryTattooVersionName = 'Version',

    [Parameter(Mandatory = $false)]
    [string]$PackageRevision,

    [Parameter(Mandatory = $false)]
    [string]$RegistryTattooRevisionName = 'PackageRevision',

    [Parameter(Mandatory = $false)]
    [bool]$RequireAllChecks = $true,

    [Parameter(Mandatory = $false)]
    [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$hasAnyCheck = (-not [string]::IsNullOrWhiteSpace($ProductCode)) -or
               (-not [string]::IsNullOrWhiteSpace($UninstallDisplayName)) -or
               (-not [string]::IsNullOrWhiteSpace($UninstallDisplayNamePattern)) -or
               (-not [string]::IsNullOrWhiteSpace($FilePath)) -or
               (-not [string]::IsNullOrWhiteSpace($RegistryTattooPath))

if (-not $hasAnyCheck) {
    throw 'At least one detection check must be specified (-ProductCode, -UninstallDisplayName, -UninstallDisplayNamePattern, -FilePath, or -RegistryTattooPath).'
}

if (-not [string]::IsNullOrWhiteSpace($PackageRevision) -and [string]::IsNullOrWhiteSpace($RegistryTattooPath)) {
    throw '-PackageRevision requires -RegistryTattooPath to be specified.'
}

if (-not [string]::IsNullOrWhiteSpace($FilePath) -and [string]::IsNullOrWhiteSpace($MinFileVersion)) {
    $MinFileVersion = $AppVersion
}

function ConvertTo-PsSingleQuotedLiteral {
    param([string]$Value)
    if ($null -eq $Value) { return "''" }
    return "'" + $Value.Replace("'", "''") + "'"
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('<#')
[void]$sb.AppendLine('.SYNOPSIS')
[void]$sb.AppendLine("    MECM / Intune detection script for $AppName ($AppVersion).")
[void]$sb.AppendLine('.DESCRIPTION')
[void]$sb.AppendLine('    Generated by winpkg-ai New-MecmDetectionScript.ps1.')
[void]$sb.AppendLine('    Outputs a non-empty line to STDOUT and exits 0 only when detected.')
[void]$sb.AppendLine('#>')
[void]$sb.AppendLine('$ErrorActionPreference = ''Stop''')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('$AppName = ' + (ConvertTo-PsSingleQuotedLiteral $AppName))
[void]$sb.AppendLine('$TargetVersion = ' + (ConvertTo-PsSingleQuotedLiteral $AppVersion))
[void]$sb.AppendLine('$RequireAllChecks = ' + $(if ($RequireAllChecks) { '$true' } else { '$false' }))
[void]$sb.AppendLine('')
[void]$sb.AppendLine('function ConvertTo-NormalizedVersion {')
[void]$sb.AppendLine('    param([string]$VersionString)')
[void]$sb.AppendLine('    if ([string]::IsNullOrWhiteSpace($VersionString)) { return $null }')
[void]$sb.AppendLine('    $normalized = $VersionString.Trim() -replace ''\s*,\s*'', ''.''')
[void]$sb.AppendLine('    if ($normalized -match ''^\s*[vV]?(\d+(?:\.\d+){0,3})'') {')
[void]$sb.AppendLine('        $parts = $Matches[1].Split(''.'')')
[void]$sb.AppendLine('        $nums = New-Object int[] 4')
[void]$sb.AppendLine('        for ($i = 0; $i -lt 4; $i++) {')
[void]$sb.AppendLine('            if ($i -lt $parts.Length) {')
[void]$sb.AppendLine('                $parsed = 0')
[void]$sb.AppendLine('                if (-not [int]::TryParse($parts[$i], [ref]$parsed)) { return $null }')
[void]$sb.AppendLine('                $nums[$i] = $parsed')
[void]$sb.AppendLine('            }')
[void]$sb.AppendLine('            else {')
[void]$sb.AppendLine('                $nums[$i] = 0')
[void]$sb.AppendLine('            }')
[void]$sb.AppendLine('        }')
[void]$sb.AppendLine('        return (New-Object System.Version($nums[0], $nums[1], $nums[2], $nums[3]))')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    return $null')
[void]$sb.AppendLine('}')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('function Test-VersionAtLeast {')
[void]$sb.AppendLine('    param([string]$Actual, [string]$Minimum)')
[void]$sb.AppendLine('    if ([string]::IsNullOrWhiteSpace($Actual)) { return $false }')
[void]$sb.AppendLine('    if ([string]::IsNullOrWhiteSpace($Minimum)) { return $true }')
[void]$sb.AppendLine('    $vActual = ConvertTo-NormalizedVersion -VersionString $Actual')
[void]$sb.AppendLine('    $vMin = ConvertTo-NormalizedVersion -VersionString $Minimum')
[void]$sb.AppendLine('    if ($null -ne $vActual -and $null -ne $vMin) {')
[void]$sb.AppendLine('        return ($vActual -ge $vMin)')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    return ([string]::Compare($Actual.Trim(), $Minimum.Trim(), $true) -eq 0)')
[void]$sb.AppendLine('}')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('function Get-RegistryHiveAndSubKey {')
[void]$sb.AppendLine('    param([string]$RegistryPath)')
[void]$sb.AppendLine('    $clean = $RegistryPath.Trim()')
[void]$sb.AppendLine('    if ($clean -match ''^(?i)(?:Registry::)?(?:HKLM:|HKEY_LOCAL_MACHINE)[\\\/]+(.+)$'') {')
[void]$sb.AppendLine('        return @{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; SubKey = ($Matches[1] -replace ''/'', ''\'') }')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    if ($clean -match ''^(?i)(?:Registry::)?(?:HKCU:|HKEY_CURRENT_USER)[\\\/]+(.+)$'') {')
[void]$sb.AppendLine('        return @{ Hive = [Microsoft.Win32.RegistryHive]::CurrentUser; SubKey = ($Matches[1] -replace ''/'', ''\'') }')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    if ($clean -match ''^(?i)(?:Registry::)?(?:HKCR:|HKEY_CLASSES_ROOT)[\\\/]+(.+)$'') {')
[void]$sb.AppendLine('        return @{ Hive = [Microsoft.Win32.RegistryHive]::ClassesRoot; SubKey = ($Matches[1] -replace ''/'', ''\'') }')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    if ($clean -match ''^(?i)(?:Registry::)?(?:HKU:|HKEY_USERS)[\\\/]+(.+)$'') {')
[void]$sb.AppendLine('        return @{ Hive = [Microsoft.Win32.RegistryHive]::Users; SubKey = ($Matches[1] -replace ''/'', ''\'') }')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    return @{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; SubKey = ($clean.TrimStart(''\'', ''/'') -replace ''/'', ''\'') }')
[void]$sb.AppendLine('}')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('try {')
[void]$sb.AppendLine('    $checkResults = New-Object System.Collections.Generic.List[bool]')
[void]$sb.AppendLine('    $registryViews = @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)')
[void]$sb.AppendLine('')

if (-not [string]::IsNullOrWhiteSpace($ProductCode)) {
    [void]$sb.AppendLine('    # Native Check: MSI ProductCode across 64-bit (Registry64) and 32-bit (Registry32) Uninstall hives')
    [void]$sb.AppendLine('    $productCode = ' + (ConvertTo-PsSingleQuotedLiteral $ProductCode))
    [void]$sb.AppendLine('    $msiSubKeyPath = "SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$productCode"')
    [void]$sb.AppendLine('    $msiDetected = $false')
    [void]$sb.AppendLine('    foreach ($regView in $registryViews) {')
    [void]$sb.AppendLine('        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $regView)')
    [void]$sb.AppendLine('        try {')
    [void]$sb.AppendLine('            $subKey = $baseKey.OpenSubKey($msiSubKeyPath)')
    [void]$sb.AppendLine('            if ($null -ne $subKey) {')
    [void]$sb.AppendLine('                try {')
    [void]$sb.AppendLine('                    $dispVer = $subKey.GetValue(''DisplayVersion'')')
    [void]$sb.AppendLine('                    if ($null -ne $dispVer -and -not [string]::IsNullOrWhiteSpace([string]$dispVer)) {')
    [void]$sb.AppendLine('                        if (Test-VersionAtLeast -Actual ([string]$dispVer) -Minimum $TargetVersion) {')
    [void]$sb.AppendLine('                            $msiDetected = $true')
    [void]$sb.AppendLine('                        }')
    [void]$sb.AppendLine('                    }')
    [void]$sb.AppendLine('                    else {')
    [void]$sb.AppendLine('                        $msiDetected = $true')
    [void]$sb.AppendLine('                    }')
    [void]$sb.AppendLine('                }')
    [void]$sb.AppendLine('                finally { $subKey.Dispose() }')
    [void]$sb.AppendLine('            }')
    [void]$sb.AppendLine('        }')
    [void]$sb.AppendLine('        finally { $baseKey.Dispose() }')
    [void]$sb.AppendLine('        if ($msiDetected) { break }')
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    $checkResults.Add($msiDetected)')
    [void]$sb.AppendLine('')
}

if (-not [string]::IsNullOrWhiteSpace($UninstallDisplayName)) {
    [void]$sb.AppendLine('    # Native Check: Uninstall DisplayName (exact) + DisplayVersion across Registry64 and Registry32')
    [void]$sb.AppendLine('    $expectedDisplayName = ' + (ConvertTo-PsSingleQuotedLiteral $UninstallDisplayName))
    [void]$sb.AppendLine('    $displayDetected = $false')
    [void]$sb.AppendLine('    foreach ($regView in $registryViews) {')
    [void]$sb.AppendLine('        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $regView)')
    [void]$sb.AppendLine('        try {')
    [void]$sb.AppendLine('            $uninstallRoot = $baseKey.OpenSubKey(''SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'')')
    [void]$sb.AppendLine('            if ($null -ne $uninstallRoot) {')
    [void]$sb.AppendLine('                try {')
    [void]$sb.AppendLine('                    foreach ($subName in $uninstallRoot.GetSubKeyNames()) {')
    [void]$sb.AppendLine('                        $entryKey = $uninstallRoot.OpenSubKey($subName)')
    [void]$sb.AppendLine('                        if ($null -eq $entryKey) { continue }')
    [void]$sb.AppendLine('                        try {')
    [void]$sb.AppendLine('                            $dn = $entryKey.GetValue(''DisplayName'')')
    [void]$sb.AppendLine('                            if ($null -ne $dn -and ([string]$dn -ieq $expectedDisplayName)) {')
    [void]$sb.AppendLine('                                $dv = $entryKey.GetValue(''DisplayVersion'')')
    [void]$sb.AppendLine('                                $verStr = if ($null -ne $dv) { [string]$dv } else { '''' }')
    [void]$sb.AppendLine('                                if (Test-VersionAtLeast -Actual $verStr -Minimum $TargetVersion) {')
    [void]$sb.AppendLine('                                    $displayDetected = $true; break')
    [void]$sb.AppendLine('                                }')
    [void]$sb.AppendLine('                            }')
    [void]$sb.AppendLine('                        }')
    [void]$sb.AppendLine('                        finally { $entryKey.Dispose() }')
    [void]$sb.AppendLine('                    }')
    [void]$sb.AppendLine('                }')
    [void]$sb.AppendLine('                finally { $uninstallRoot.Dispose() }')
    [void]$sb.AppendLine('            }')
    [void]$sb.AppendLine('        }')
    [void]$sb.AppendLine('        finally { $baseKey.Dispose() }')
    [void]$sb.AppendLine('        if ($displayDetected) { break }')
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    $checkResults.Add($displayDetected)')
    [void]$sb.AppendLine('')
}

if (-not [string]::IsNullOrWhiteSpace($UninstallDisplayNamePattern)) {
    [void]$sb.AppendLine('    # Native Check: Uninstall DisplayName (wildcard -ilike) + DisplayVersion across Registry64 and Registry32')
    [void]$sb.AppendLine('    $displayNamePattern = ' + (ConvertTo-PsSingleQuotedLiteral $UninstallDisplayNamePattern))
    [void]$sb.AppendLine('    $patternDetected = $false')
    [void]$sb.AppendLine('    foreach ($regView in $registryViews) {')
    [void]$sb.AppendLine('        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $regView)')
    [void]$sb.AppendLine('        try {')
    [void]$sb.AppendLine('            $uninstallRoot = $baseKey.OpenSubKey(''SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'')')
    [void]$sb.AppendLine('            if ($null -ne $uninstallRoot) {')
    [void]$sb.AppendLine('                try {')
    [void]$sb.AppendLine('                    foreach ($subName in $uninstallRoot.GetSubKeyNames()) {')
    [void]$sb.AppendLine('                        $entryKey = $uninstallRoot.OpenSubKey($subName)')
    [void]$sb.AppendLine('                        if ($null -eq $entryKey) { continue }')
    [void]$sb.AppendLine('                        try {')
    [void]$sb.AppendLine('                            $dn = $entryKey.GetValue(''DisplayName'')')
    [void]$sb.AppendLine('                            if ($null -ne $dn -and ([string]$dn -ilike $displayNamePattern)) {')
    [void]$sb.AppendLine('                                $dv = $entryKey.GetValue(''DisplayVersion'')')
    [void]$sb.AppendLine('                                $verStr = if ($null -ne $dv) { [string]$dv } else { '''' }')
    [void]$sb.AppendLine('                                if (Test-VersionAtLeast -Actual $verStr -Minimum $TargetVersion) {')
    [void]$sb.AppendLine('                                    $patternDetected = $true; break')
    [void]$sb.AppendLine('                                }')
    [void]$sb.AppendLine('                            }')
    [void]$sb.AppendLine('                        }')
    [void]$sb.AppendLine('                        finally { $entryKey.Dispose() }')
    [void]$sb.AppendLine('                    }')
    [void]$sb.AppendLine('                }')
    [void]$sb.AppendLine('                finally { $uninstallRoot.Dispose() }')
    [void]$sb.AppendLine('            }')
    [void]$sb.AppendLine('        }')
    [void]$sb.AppendLine('        finally { $baseKey.Dispose() }')
    [void]$sb.AppendLine('        if ($patternDetected) { break }')
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    $checkResults.Add($patternDetected)')
    [void]$sb.AppendLine('')
}

if (-not [string]::IsNullOrWhiteSpace($FilePath)) {
    [void]$sb.AppendLine('    # Native Check: File existence and minimum version')
    [void]$sb.AppendLine('    $expectedFile = ' + (ConvertTo-PsSingleQuotedLiteral $FilePath))
    [void]$sb.AppendLine('    $minFileVer = ' + (ConvertTo-PsSingleQuotedLiteral $MinFileVersion))
    [void]$sb.AppendLine('    $fileDetected = $false')
    [void]$sb.AppendLine('    if (Test-Path -LiteralPath $expectedFile -PathType Leaf) {')
    [void]$sb.AppendLine('        $verInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($expectedFile)')
    [void]$sb.AppendLine('        $actualFileVer = if (-not [string]::IsNullOrWhiteSpace($verInfo.FileVersion)) { $verInfo.FileVersion } else { $verInfo.ProductVersion }')
    [void]$sb.AppendLine('        if ([string]::IsNullOrWhiteSpace($actualFileVer)) {')
    [void]$sb.AppendLine('            # File has no embedded version resource; fall back to existence check')
    [void]$sb.AppendLine('            $fileDetected = $true')
    [void]$sb.AppendLine('        }')
    [void]$sb.AppendLine('        else {')
    [void]$sb.AppendLine('            $fileDetected = Test-VersionAtLeast -Actual $actualFileVer -Minimum $minFileVer')
    [void]$sb.AppendLine('        }')
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    $checkResults.Add($fileDetected)')
    [void]$sb.AppendLine('')
}

if (-not [string]::IsNullOrWhiteSpace($RegistryTattooPath)) {
    [void]$sb.AppendLine('    # Custom Check: Enterprise registry tattoo key, version, and optional PackageRevision (Registry64)')
    [void]$sb.AppendLine('    $tattooPath = ' + (ConvertTo-PsSingleQuotedLiteral $RegistryTattooPath))
    [void]$sb.AppendLine('    $tattooVerName = ' + (ConvertTo-PsSingleQuotedLiteral $RegistryTattooVersionName))
    [void]$sb.AppendLine('    $expectedRevision = ' + (ConvertTo-PsSingleQuotedLiteral $PackageRevision))
    [void]$sb.AppendLine('    $tattooRevName = ' + (ConvertTo-PsSingleQuotedLiteral $RegistryTattooRevisionName))
    [void]$sb.AppendLine('    $tattooDetected = $false')
    [void]$sb.AppendLine('    $tattooTarget = Get-RegistryHiveAndSubKey -RegistryPath $tattooPath')
    [void]$sb.AppendLine('    $tattooBase = [Microsoft.Win32.RegistryKey]::OpenBaseKey($tattooTarget.Hive, [Microsoft.Win32.RegistryView]::Registry64)')
    [void]$sb.AppendLine('    try {')
    [void]$sb.AppendLine('        $tattooKey = $tattooBase.OpenSubKey($tattooTarget.SubKey)')
    [void]$sb.AppendLine('        if ($null -ne $tattooKey) {')
    [void]$sb.AppendLine('            try {')
    [void]$sb.AppendLine('                $verVal = $tattooKey.GetValue($tattooVerName)')
    [void]$sb.AppendLine('                $verOk = ($null -ne $verVal) -and (Test-VersionAtLeast -Actual ([string]$verVal) -Minimum $TargetVersion)')
    [void]$sb.AppendLine('                $revOk = $true')
    [void]$sb.AppendLine('                if (-not [string]::IsNullOrWhiteSpace($expectedRevision)) {')
    [void]$sb.AppendLine('                    $revVal = $tattooKey.GetValue($tattooRevName)')
    [void]$sb.AppendLine('                    $revOk = ($null -ne $revVal) -and ([string]::Compare(([string]$revVal).Trim(), $expectedRevision.Trim(), $true) -eq 0)')
    [void]$sb.AppendLine('                }')
    [void]$sb.AppendLine('                $tattooDetected = ($verOk -and $revOk)')
    [void]$sb.AppendLine('            }')
    [void]$sb.AppendLine('            finally { $tattooKey.Dispose() }')
    [void]$sb.AppendLine('        }')
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    finally { $tattooBase.Dispose() }')
    [void]$sb.AppendLine('    $checkResults.Add($tattooDetected)')
    [void]$sb.AppendLine('')
}

[void]$sb.AppendLine('    $isDetected = $false')
[void]$sb.AppendLine('    if ($checkResults.Count -gt 0) {')
[void]$sb.AppendLine('        if ($RequireAllChecks) {')
[void]$sb.AppendLine('            $isDetected = -not ($checkResults -contains $false)')
[void]$sb.AppendLine('        }')
[void]$sb.AppendLine('        else {')
[void]$sb.AppendLine('            $isDetected = ($checkResults -contains $true)')
[void]$sb.AppendLine('        }')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('    if ($isDetected) {')
[void]$sb.AppendLine('        Write-Output "Detected: $AppName $TargetVersion"')
[void]$sb.AppendLine('    }')
[void]$sb.AppendLine('    exit 0')
[void]$sb.AppendLine('}')
[void]$sb.AppendLine('catch {')
[void]$sb.AppendLine('    # Suppress errors to satisfy MECM/Intune detection contract (empty STDOUT + exit 0 = not detected)')
[void]$sb.AppendLine('    exit 0')
[void]$sb.AppendLine('}')

$scriptText = $sb.ToString()

if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    $parentDir = Split-Path -Path $OutputPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }
    $utf8WithBom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($OutputPath, $scriptText, $utf8WithBom)

    [PSCustomObject]@{
        AppName          = $AppName
        AppVersion       = $AppVersion
        PackageRevision  = $PackageRevision
        OutputPath       = (Resolve-Path -LiteralPath $OutputPath).ProviderPath
        RequireAllChecks = $RequireAllChecks
    }
}
else {
    $scriptText
}
