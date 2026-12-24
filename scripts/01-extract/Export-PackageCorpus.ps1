<#
.SYNOPSIS
    Extracts lightweight packaging scripts and config files while inventorying installer binaries.

.DESCRIPTION
    Walks a source directory of enterprise Windows application packages, copies only lightweight
    text/script/configuration files (preserving directory structure), skips installer binaries
    and oversized files, and generates inventory.csv recording every skipped binary or oversized
    artifact along with its inferred installer type.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER SourcePath
    Path to the root directory containing legacy application packages.

.PARAMETER OutputPath
    Destination directory where the extracted script corpus and inventory.csv will be written.

.PARAMETER IncludeExtensions
    Wildcard patterns of lightweight script/config files to copy.
    Defaults to: *.ps1, *.psm1, *.psd1, *.cmd, *.bat, *.xml, *.json, *.ini, *.txt, *.md.

.PARAMETER MaxFileSizeKB
    Maximum file size in kilobytes eligible to be copied into the extracted corpus.
    Files exceeding this threshold are skipped and recorded in inventory.csv. Defaults to 2048 KB.

.EXAMPLE
    .\Export-PackageCorpus.ps1 -SourcePath .\examples\synthetic-corpus -OutputPath .\tmp\01-extracted

.EXAMPLE
    .\Export-PackageCorpus.ps1 -SourcePath \\fileserver\Apps -OutputPath C:\Work\corpus -MaxFileSizeKB 1024
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$SourcePath,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter(Mandatory = $false)]
    [string[]]$IncludeExtensions = @(
        '*.ps1', '*.psm1', '*.psd1', '*.cmd', '*.bat',
        '*.xml', '*.json', '*.ini', '*.txt', '*.md'
    ),

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 102400)]
    [int]$MaxFileSizeKB = 2048
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-NormalizedRelativePath {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$FullPath
    )
    $normalizedBase = [System.IO.Path]::GetFullPath($BasePath).TrimEnd('\', '/')
    $normalizedFull = [System.IO.Path]::GetFullPath($FullPath)
    if ($normalizedFull.StartsWith($normalizedBase, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $normalizedFull.Substring($normalizedBase.Length).TrimStart('\', '/')
        return ($rel -replace '\\', '/')
    }
    return ($normalizedFull -replace '\\', '/')
}

function Get-LogicalPackageName {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath
    )
    $segments = @($RelativePath -split '/')
    if ($segments.Count -ge 3 -and $segments[0] -ieq 'packages') {
        return $segments[1]
    }
    if ($segments.Count -ge 2) {
        return $segments[0]
    }
    return '(Root)'
}

function Get-InferredInstallerType {
    param(
        [Parameter(Mandatory = $true)][string]$Extension,
        [Parameter(Mandatory = $false)][switch]$IsOversizedText
    )
    if ($IsOversizedText) {
        return 'OversizedText'
    }
    switch ($Extension.ToLowerInvariant()) {
        '.msi'        { return 'MSI' }
        '.mst'        { return 'MSI-Transform' }
        '.msp'        { return 'MSI-Patch' }
        '.exe'        { return 'EXE' }
        '.msix'       { return 'MSIX' }
        '.msixbundle' { return 'MSIX' }
        '.appx'       { return 'MSIX' }
        '.appxbundle' { return 'MSIX' }
        '.intunewin'  { return 'IntuneWin32' }
        '.cab'        { return 'Archive' }
        '.zip'        { return 'Archive' }
        '.7z'         { return 'Archive' }
        '.wim'        { return 'Archive' }
        '.iso'        { return 'Archive' }
        default       { return 'Binary' }
    }
}

$resolvedSource = (Resolve-Path -LiteralPath $SourcePath).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedSource -PathType Container)) {
    throw "SourcePath '$SourcePath' is not a directory."
}

if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}
$resolvedOutput = (Resolve-Path -LiteralPath $OutputPath).ProviderPath

# Explicit binary / payload extensions that are NEVER copied even if small
$binaryExtensions = @(
    '.msi', '.exe', '.cab', '.zip', '.wim', '.msp', '.mst', '.iso', '.7z',
    '.msix', '.msixbundle', '.appx', '.appxbundle', '.intunewin',
    '.dll', '.ocx', '.sys', '.drv', '.bin', '.dat', '.dmg', '.pkg', '.tar', '.gz'
)

# Normalize include extensions into lowercase '.ext' strings
$allowedExtSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($pattern in $IncludeExtensions) {
    $clean = $pattern.Trim()
    if ($clean.StartsWith('*')) {
        $clean = $clean.Substring(1)
    }
    if (-not $clean.StartsWith('.')) {
        $clean = '.' + $clean
    }
    [void]$allowedExtSet.Add($clean)
}

$maxBytes = [int64]$MaxFileSizeKB * 1024
$allFiles = @(Get-ChildItem -LiteralPath $resolvedSource -Recurse -File)

$copiedCount = 0
$inventoryRows = New-Object System.Collections.Generic.List[object]

foreach ($file in $allFiles) {
    $relPath = Get-NormalizedRelativePath -BasePath $resolvedSource -FullPath $file.FullName
    $ext = $file.Extension.ToLowerInvariant()
    $pkgName = Get-LogicalPackageName -RelativePath $relPath

    $isKnownBinary = $binaryExtensions -contains $ext
    $isAllowedExt = $allowedExtSet.Contains($ext)

    if (-not $isKnownBinary -and $isAllowedExt -and $file.Length -le $maxBytes) {
        $destFile = Join-Path -Path $resolvedOutput -ChildPath ($relPath -replace '/', '\')
        $destDir = Split-Path -Path $destFile -Parent
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $file.FullName -Destination $destFile -Force
        $copiedCount++
    }
    elseif ($isKnownBinary -or ($isAllowedExt -and $file.Length -gt $maxBytes) -or (-not $isAllowedExt)) {
        $isOversizedText = (-not $isKnownBinary) -and $isAllowedExt -and ($file.Length -gt $maxBytes)
        $inferredType = Get-InferredInstallerType -Extension $ext -IsOversizedText:$isOversizedText

        $inventoryRows.Add([PSCustomObject]@{
            PackageName           = $pkgName
            RelativePath          = $relPath
            FileName              = $file.Name
            Extension             = $ext
            SizeBytes             = [int64]$file.Length
            InferredInstallerType = $inferredType
        })
    }
}

$inventoryCsvPath = Join-Path -Path $resolvedOutput -ChildPath 'inventory.csv'
if ($inventoryRows.Count -gt 0) {
    $inventoryRows | Export-Csv -LiteralPath $inventoryCsvPath -NoTypeInformation -Encoding UTF8
}
else {
    # Always emit header row so downstream tooling has a consistent schema
    [System.IO.File]::WriteAllText(
        $inventoryCsvPath,
        '"PackageName","RelativePath","FileName","Extension","SizeBytes","InferredInstallerType"' + [Environment]::NewLine,
        (New-Object System.Text.UTF8Encoding($false))
    )
}

$summary = [PSCustomObject]@{
    SourcePath          = $resolvedSource
    OutputPath          = $resolvedOutput
    TotalFilesScanned   = $allFiles.Count
    ScriptsCopied       = $copiedCount
    BinariesInventoried = $inventoryRows.Count
    InventoryCsvPath    = $inventoryCsvPath
}

Write-Verbose ("Extracted {0} script/config files and inventoried {1} binary/skipped files to '{2}'." -f $copiedCount, $inventoryRows.Count, $resolvedOutput)
$summary
