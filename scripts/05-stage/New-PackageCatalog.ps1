<#
.SYNOPSIS
    Generates a Markdown application catalog (CATALOG.md) from per-app manifest.yaml files.

.DESCRIPTION
    Scans a packaging monorepo packages directory for manifest.yaml files (supporting both
    <PackagesRoot>\<vendor>\<app>\manifest.yaml and <PackagesRoot>\packages\<vendor>\<app>\manifest.yaml),
    parses each manifest using a zero-dependency pure PowerShell YAML subset parser, and emits a
    sorted, browsable Markdown CATALOG.md with summary metrics and clickable links to each app folder.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+ with zero external modules required.

.PARAMETER PackagesRoot
    Path to the directory containing <vendor>/<app>/manifest.yaml folders, or a repository root
    containing a packages/<vendor>/<app>/manifest.yaml tree.

.PARAMETER OutputPath
    Optional path where the generated CATALOG.md will be written (UTF-8 without BOM). If omitted,
    the generated Markdown text is returned directly to the pipeline.

.PARAMETER RelativeLinkBase
    Relative path prefix prepended to each app's folder link inside CATALOG.md (default: 'packages').
    Pass an empty string '' if CATALOG.md lives inside the packages root itself.

.EXAMPLE
    .\scripts\05-stage\New-PackageCatalog.ps1 `
        -PackagesRoot .\examples\org-monorepo-blueprint\packages `
        -OutputPath .\examples\org-monorepo-blueprint\CATALOG.md

.EXAMPLE
    .\scripts\05-stage\New-PackageCatalog.ps1 `
        -PackagesRoot .\examples\org-monorepo-blueprint `
        -OutputPath .\examples\org-monorepo-blueprint\CATALOG.md `
        -RelativeLinkBase 'packages'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$PackagesRoot,

    [Parameter(Mandatory = $false)]
    [string]$OutputPath,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [string]$RelativeLinkBase = 'packages'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $PackagesRoot -PathType Container)) {
    throw "PackagesRoot directory not found: $PackagesRoot"
}

function ConvertFrom-YamlScalar {
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$RawValue
    )

    if ($null -eq $RawValue) {
        return ''
    }

    $trimmed = $RawValue.Trim()
    if ($trimmed.Length -eq 0) {
        return ''
    }

    # Double-quoted scalar
    if ($trimmed.StartsWith('"') -and $trimmed.EndsWith('"') -and $trimmed.Length -ge 2) {
        $inner = $trimmed.Substring(1, $trimmed.Length - 2)
        $inner = $inner.Replace('\"', '"').Replace('\\', '\')
        return $inner
    }

    # Single-quoted scalar
    if ($trimmed.StartsWith("'") -and $trimmed.EndsWith("'") -and $trimmed.Length -ge 2) {
        $inner = $trimmed.Substring(1, $trimmed.Length - 2)
        return $inner.Replace("''", "'")
    }

    # Inline flow sequence: ["MECM", "Intune"] or [MECM, Intune]
    if ($trimmed.StartsWith('[') -and $trimmed.EndsWith(']')) {
        $listBody = $trimmed.Substring(1, $trimmed.Length - 2).Trim()
        $items = New-Object System.Collections.Generic.List[string]
        if ($listBody.Length -gt 0) {
            $buf = New-Object System.Text.StringBuilder
            $inSingle = $false
            $inDouble = $false
            for ($idx = 0; $idx -lt $listBody.Length; $idx++) {
                $ch = $listBody[$idx]
                if ($ch -eq "'" -and -not $inDouble) {
                    $inSingle = -not $inSingle
                    [void]$buf.Append($ch)
                }
                elseif ($ch -eq '"' -and -not $inSingle) {
                    $inDouble = -not $inDouble
                    [void]$buf.Append($ch)
                }
                elseif ($ch -eq ',' -and -not $inSingle -and -not $inDouble) {
                    $items.Add([string](ConvertFrom-YamlScalar -RawValue $buf.ToString()))
                    [void]$buf.Clear()
                }
                else {
                    [void]$buf.Append($ch)
                }
            }
            if ($buf.Length -gt 0) {
                $items.Add([string](ConvertFrom-YamlScalar -RawValue $buf.ToString()))
            }
        }
        return ,$items.ToArray()
    }

    return $trimmed
}

function Get-YamlLineWithoutComment {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Line
    )

    $inSingle = $false
    $inDouble = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $ch = $Line[$i]
        if ($ch -eq "'" -and -not $inDouble) {
            $inSingle = -not $inSingle
        }
        elseif ($ch -eq '"' -and -not $inSingle) {
            $prevEscaped = ($i -gt 0 -and $Line[$i - 1] -eq '\')
            if (-not $prevEscaped) {
                $inDouble = -not $inDouble
            }
        }
        elseif ($ch -eq '#' -and -not $inSingle -and -not $inDouble) {
            if ($i -eq 0 -or [char]::IsWhiteSpace($Line[$i - 1])) {
                return $Line.Substring(0, $i).TrimEnd()
            }
        }
    }

    return $Line.TrimEnd()
}

function ConvertFrom-SimpleYaml {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$YamlText
    )

    $rawLines = $YamlText -split "\r?\n"
    $parsedLines = New-Object System.Collections.Generic.List[hashtable]

    foreach ($rawLine in $rawLines) {
        $cleanLine = Get-YamlLineWithoutComment -Line $rawLine
        if ([string]::IsNullOrWhiteSpace($cleanLine)) {
            continue
        }
        $trimmed = $cleanLine.Trim()
        if ($trimmed -eq '---' -or $trimmed -eq '...') {
            continue
        }

        $indent = 0
        while ($indent -lt $cleanLine.Length -and $cleanLine[$indent] -eq ' ') {
            $indent++
        }

        $parsedLines.Add(@{
            Indent = $indent
            Text   = $cleanLine.Substring($indent)
        })
    }

    $root = [ordered]@{}
    if ($parsedLines.Count -eq 0) {
        return $root
    }

    # Stack frames: @{ Indent = <int>; Container = <ordered hashtable or List[object]>; Kind = 'Map'|'List' }
    $stack = New-Object System.Collections.Generic.List[hashtable]
    $stack.Add(@{ Indent = -1; Container = $root; Kind = 'Map' })

    for ($i = 0; $i -lt $parsedLines.Count; $i++) {
        $line = $parsedLines[$i]
        $indent = [int]$line.Indent
        $text = [string]$line.Text

        $isSequenceItem = ($text -match '^-\s*(.*)$')
        while ($stack.Count -gt 1) {
            $currentTop = $stack[$stack.Count - 1]
            $topIndent = [int]$currentTop.Indent
            if ($isSequenceItem -and $currentTop.Kind -eq 'List' -and $indent -eq $topIndent) {
                break
            }
            if ($indent -le $topIndent) {
                $stack.RemoveAt($stack.Count - 1)
            }
            else {
                break
            }
        }

        $top = $stack[$stack.Count - 1]

        # Sequence item: "- ..."
        if ($isSequenceItem) {
            $itemRest = $Matches[1].Trim()

            if ($top.Kind -ne 'List') {
                continue
            }

            if ($itemRest.Length -eq 0) {
                $childMap = [ordered]@{}
                $top.Container.Add($childMap)
                $stack.Add(@{ Indent = $indent; Container = $childMap; Kind = 'Map' })
            }
            elseif ($itemRest -match '^([A-Za-z0-9_.-]+)\s*:(?:\s*(.*))?$') {
                $itemKey = $Matches[1]
                $itemValRaw = if ($null -ne $Matches[2]) { $Matches[2].Trim() } else { '' }
                $childMap = [ordered]@{}
                if ($itemValRaw.Length -gt 0) {
                    $childMap[$itemKey] = ConvertFrom-YamlScalar -RawValue $itemValRaw
                }
                else {
                    $childMap[$itemKey] = ''
                }
                $top.Container.Add($childMap)
                $stack.Add(@{ Indent = $indent; Container = $childMap; Kind = 'Map' })
            }
            else {
                $top.Container.Add((ConvertFrom-YamlScalar -RawValue $itemRest))
            }
            continue
        }

        # Mapping entry: "key: value" or "key:"
        if ($text -match '^([A-Za-z0-9_.-]+)\s*:(?:\s*(.*))?$') {
            $key = $Matches[1]
            $valRaw = if ($null -ne $Matches[2]) { $Matches[2].Trim() } else { '' }

            if ($top.Kind -ne 'Map') {
                continue
            }

            if ($valRaw.Length -gt 0) {
                $top.Container[$key] = ConvertFrom-YamlScalar -RawValue $valRaw
            }
            else {
                # Peek next line to decide whether nested container is a List or Map
                $nextIsList = $false
                if (($i + 1) -lt $parsedLines.Count) {
                    $nextLine = $parsedLines[$i + 1]
                    if ([int]$nextLine.Indent -ge $indent -and ([string]$nextLine.Text) -match '^-\s*') {
                        $nextIsList = $true
                    }
                }

                if ($nextIsList) {
                    $newList = New-Object System.Collections.Generic.List[object]
                    $top.Container[$key] = $newList
                    $stack.Add(@{ Indent = $indent; Container = $newList; Kind = 'List' })
                }
                else {
                    $newMap = [ordered]@{}
                    $top.Container[$key] = $newMap
                    $stack.Add(@{ Indent = $indent; Container = $newMap; Kind = 'Map' })
                }
            }
        }
    }

    return $root
}

function Get-MapValue {
    param(
        [Parameter(Mandatory = $false)]
        $Map,

        [Parameter(Mandatory = $true)]
        [string]$Key,

        [Parameter(Mandatory = $false)]
        $Default = ''
    )

    if ($null -eq $Map) {
        return $Default
    }
    if ($Map -is [System.Collections.IDictionary] -and $Map.Contains($Key)) {
        return $Map[$Key]
    }
    return $Default
}

function Format-MarkdownCell {
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return '-'
    }
    return $Value.Trim().Replace('|', '\|')
}

function ConvertTo-StatusLabel {
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Status
    )

    if ([string]::IsNullOrWhiteSpace($Status)) {
        return 'Active'
    }

    $normalized = $Status.Trim().ToLowerInvariant()
    switch ($normalized) {
        'active'     { return 'Active' }
        'deprecated' { return 'Deprecated' }
        'pilot'      { return 'Pilot' }
        'retired'    { return 'Retired' }
        default      { return ($normalized.Substring(0, 1).ToUpperInvariant() + $normalized.Substring(1)) }
    }
}

$resolvedInputRoot = (Resolve-Path -LiteralPath $PackagesRoot).ProviderPath
$scanRoot = $resolvedInputRoot

# Support passing either ".../packages" or a repo root containing a "packages" subdirectory.
$directManifests = @(Get-ChildItem -LiteralPath $resolvedInputRoot -Filter 'manifest.yaml' -Recurse -File -ErrorAction SilentlyContinue)
$nestedPackagesDir = Join-Path -Path $resolvedInputRoot -ChildPath 'packages'
if (Test-Path -LiteralPath $nestedPackagesDir -PathType Container) {
    $nestedManifests = @(Get-ChildItem -LiteralPath $nestedPackagesDir -Filter 'manifest.yaml' -Recurse -File -ErrorAction SilentlyContinue)
    if ($nestedManifests.Count -gt 0 -and $nestedManifests.Count -eq $directManifests.Count) {
        $scanRoot = (Resolve-Path -LiteralPath $nestedPackagesDir).ProviderPath
        $directManifests = $nestedManifests
    }
}

$normalizedLinkBase = $RelativeLinkBase.Trim().Replace('\', '/').Trim('/')

$entries = New-Object System.Collections.Generic.List[PSCustomObject]

foreach ($manifestFile in $directManifests) {
    $yamlContent = [System.IO.File]::ReadAllText($manifestFile.FullName)
    $parsed = ConvertFrom-SimpleYaml -YamlText $yamlContent

    $appDir = $manifestFile.Directory.FullName
    $relDir = $appDir.Substring($scanRoot.Length).TrimStart('\', '/').Replace('\', '/')
    $pathSegments = @($relDir -split '/' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

    $fallbackVendor = if ($pathSegments.Count -ge 2) { $pathSegments[0] } else { '' }
    $fallbackId = if ($pathSegments.Count -ge 1) { $pathSegments[$pathSegments.Count - 1] } else { $manifestFile.Directory.Name }

    # Support canonical top-level schema (id, vendor, name, version, ...) and legacy nested package: schema
    $pkgSection = Get-MapValue -Map $parsed -Key 'package' -Default $null

    $appId = [string](Get-MapValue -Map $parsed -Key 'id' -Default '')
    if ([string]::IsNullOrWhiteSpace($appId)) {
        $appId = [string](Get-MapValue -Map $pkgSection -Key 'id' -Default $fallbackId)
    }

    $vendor = [string](Get-MapValue -Map $parsed -Key 'vendor' -Default '')
    if ([string]::IsNullOrWhiteSpace($vendor)) {
        $vendor = [string](Get-MapValue -Map $pkgSection -Key 'vendor' -Default $fallbackVendor)
    }

    $appName = [string](Get-MapValue -Map $parsed -Key 'name' -Default '')
    if ([string]::IsNullOrWhiteSpace($appName)) {
        $appName = [string](Get-MapValue -Map $pkgSection -Key 'displayName' -Default $appId)
    }

    $version = [string](Get-MapValue -Map $parsed -Key 'version' -Default '')
    if ([string]::IsNullOrWhiteSpace($version)) {
        $version = [string](Get-MapValue -Map $pkgSection -Key 'vendorVersion' -Default '0.0.0')
    }

    $packageRevision = [string](Get-MapValue -Map $parsed -Key 'packageRevision' -Default '')
    if ([string]::IsNullOrWhiteSpace($packageRevision)) {
        $packageRevision = [string](Get-MapValue -Map $pkgSection -Key 'packageRevision' -Default '1')
    }

    $owner = [string](Get-MapValue -Map $parsed -Key 'owner' -Default '')
    if ([string]::IsNullOrWhiteSpace($owner)) {
        $owner = [string](Get-MapValue -Map $pkgSection -Key 'ownerTeam' -Default 'unassigned')
    }

    $statusRaw = [string](Get-MapValue -Map $parsed -Key 'status' -Default 'active')
    $statusLabel = ConvertTo-StatusLabel -Status $statusRaw

    $rawTargets = Get-MapValue -Map $parsed -Key 'targets' -Default @()
    $targetList = New-Object System.Collections.Generic.List[string]
    if ($rawTargets -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($rawTargets)) {
            $targetList.Add($rawTargets.Trim())
        }
    }
    elseif ($null -ne $rawTargets) {
        foreach ($t in @($rawTargets)) {
            $ts = [string]$t
            if (-not [string]::IsNullOrWhiteSpace($ts)) {
                $targetList.Add($ts.Trim())
            }
        }
    }
    $targetsArray = @($targetList.ToArray())

    $frameworkSection = Get-MapValue -Map $parsed -Key 'framework' -Default $null
    $fwName = [string](Get-MapValue -Map $frameworkSection -Key 'name' -Default '')
    $fwVersion = [string](Get-MapValue -Map $frameworkSection -Key 'version' -Default '')
    $frameworkDisplay = if (-not [string]::IsNullOrWhiteSpace($fwName) -and -not [string]::IsNullOrWhiteSpace($fwVersion)) {
        "$fwName@$fwVersion"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($fwVersion)) {
        $fwVersion
    }
    elseif (-not [string]::IsNullOrWhiteSpace($fwName)) {
        $fwName
    }
    else {
        'unpinned'
    }

    $relativeLink = if ([string]::IsNullOrWhiteSpace($normalizedLinkBase)) {
        if ([string]::IsNullOrWhiteSpace($relDir)) { './' } else { "$relDir/" }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($relDir)) { "$normalizedLinkBase/" } else { "$normalizedLinkBase/$relDir/" }
    }

    $entries.Add([PSCustomObject]@{
        Id              = $appId
        Name            = $appName
        Vendor          = $vendor
        Version         = $version
        PackageRevision = $packageRevision
        Targets         = $targetsArray
        TargetsDisplay  = if ($targetsArray.Count -gt 0) { $targetsArray -join ', ' } else { '-' }
        Framework       = $frameworkDisplay
        Owner           = $owner
        Status          = $statusLabel
        RelativeLink    = $relativeLink
        ManifestPath    = $manifestFile.FullName
    })
}

$sortedEntries = @($entries | Sort-Object -Property @{ Expression = { $_.Vendor.ToLowerInvariant() } }, @{ Expression = { $_.Name.ToLowerInvariant() } }, @{ Expression = { $_.Id.ToLowerInvariant() } })

$totalCount = $sortedEntries.Count
$activeCount = @($sortedEntries | Where-Object { $_.Status -eq 'Active' }).Count
$deprecatedCount = @($sortedEntries | Where-Object { $_.Status -eq 'Deprecated' }).Count
$otherStatusCount = $totalCount - $activeCount - $deprecatedCount
$mecmCount = @($sortedEntries | Where-Object { @($_.Targets | Where-Object { $_ -ieq 'MECM' }).Count -gt 0 }).Count
$intuneCount = @($sortedEntries | Where-Object { @($_.Targets | Where-Object { $_ -ieq 'Intune' }).Count -gt 0 }).Count
$dualPlatformCount = @($sortedEntries | Where-Object {
    (@($_.Targets | Where-Object { $_ -ieq 'MECM' }).Count -gt 0) -and
    (@($_.Targets | Where-Object { $_ -ieq 'Intune' }).Count -gt 0)
}).Count

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('# Application Package Catalog')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('> Auto-generated from `manifest.yaml` files by `scripts/05-stage/New-PackageCatalog.ps1`. Do not edit this file manually; update each app''s `manifest.yaml` and re-run the catalog generator in CI.')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Catalog Summary')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| Metric | Count |')
[void]$sb.AppendLine('| :--- | ---: |')
[void]$sb.AppendLine("| **Total Applications** | $totalCount |")
[void]$sb.AppendLine("| **Active** | $activeCount |")
[void]$sb.AppendLine("| **Deprecated** | $deprecatedCount |")
if ($otherStatusCount -gt 0) {
    [void]$sb.AppendLine("| **Other Status** | $otherStatusCount |")
}
[void]$sb.AppendLine("| **MECM Coverage** | $mecmCount |")
[void]$sb.AppendLine("| **Intune Coverage** | $intuneCount |")
[void]$sb.AppendLine("| **Dual-Platform (MECM + Intune)** | $dualPlatformCount |")
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Applications')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| App | Vendor | Version (Rev) | Targets | Framework | Owner | Status |')
[void]$sb.AppendLine('| :--- | :--- | :--- | :--- | :--- | :--- | :--- |')

foreach ($entry in $sortedEntries) {
    $appLabel = Format-MarkdownCell -Value $entry.Name
    $vendorCell = Format-MarkdownCell -Value $entry.Vendor
    $verRevCell = '`' + (Format-MarkdownCell -Value $entry.Version) + '` (r' + (Format-MarkdownCell -Value $entry.PackageRevision) + ')'
    $targetsCell = Format-MarkdownCell -Value $entry.TargetsDisplay
    $frameworkCell = '`' + (Format-MarkdownCell -Value $entry.Framework) + '`'
    $ownerCell = '`' + (Format-MarkdownCell -Value $entry.Owner) + '`'
    $statusCell = Format-MarkdownCell -Value $entry.Status

    [void]$sb.AppendLine("| [$appLabel]($($entry.RelativeLink)) | $vendorCell | $verRevCell | $targetsCell | $frameworkCell | $ownerCell | $statusCell |")
}

$catalogMarkdown = $sb.ToString()

if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    $parentDir = Split-Path -Path $OutputPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($OutputPath, $catalogMarkdown, $utf8NoBom)

    [PSCustomObject]@{
        OutputPath        = (Resolve-Path -LiteralPath $OutputPath).ProviderPath
        TotalApps         = $totalCount
        ActiveApps        = $activeCount
        DeprecatedApps    = $deprecatedCount
        MecmCoverage      = $mecmCount
        IntuneCoverage    = $intuneCount
        DualPlatformApps  = $dualPlatformCount
    }
}
else {
    $catalogMarkdown
}
