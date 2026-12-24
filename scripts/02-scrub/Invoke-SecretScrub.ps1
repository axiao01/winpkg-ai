<#
.SYNOPSIS
    Scrubs secrets and optional internal network identifiers from an extracted packaging corpus.

.DESCRIPTION
    Scans lightweight script and configuration files in InputPath, replaces sensitive values
    (license/product keys, hardcoded passwords, secrets, tokens, connection strings, bearer tokens,
    JWTs, private keys, and optionally internal UNC paths, FQDNs, and RFC1918 IP addresses) with
    deterministic placeholders while preserving PowerShell syntax and MSI ProductCode GUIDs.

    Emits redaction-report.json and redaction-report.md summarizing file paths, line numbers,
    and rule names WITHOUT ever logging raw secret values or source line text.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER InputPath
    Directory containing the extracted script corpus to scrub.

.PARAMETER OutputPath
    Directory where scrubbed files, redaction-report.json, and redaction-report.md will be written.

.PARAMETER RedactInternalHosts
    When specified, also redacts internal UNC paths (\\server\share), internal FQDNs
    (*.corp, *.local, *.internal, *.lan, *.ad, *.intra), and RFC1918 private IPv4 addresses.

.EXAMPLE
    .\Invoke-SecretScrub.ps1 -InputPath .\tmp\01-extracted -OutputPath .\tmp\02-scrubbed -RedactInternalHosts

.EXAMPLE
    .\Invoke-SecretScrub.ps1 -InputPath .\tmp\01-extracted -OutputPath .\tmp\02-scrubbed
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$InputPath,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter(Mandatory = $false)]
    [switch]$RedactInternalHosts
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

$resolvedInput = (Resolve-Path -LiteralPath $InputPath).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedInput -PathType Container)) {
    throw "InputPath '$InputPath' is not a directory."
}

if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}
$resolvedOutput = (Resolve-Path -LiteralPath $OutputPath).ProviderPath

# Ordered redaction rules: more specific rules run first to avoid partial matches
$rules = New-Object System.Collections.Generic.List[hashtable]

$rules.Add(@{
    Name        = 'PRIVATE_KEY'
    Placeholder = '<REDACTED:PRIVATE_KEY>'
    Pattern     = '-----BEGIN (?:RSA |DSA |EC |OPENSSH |PGP )?PRIVATE KEY-----'
    Replacement = '<REDACTED:PRIVATE_KEY>'
    LineGuard   = $null
})

$rules.Add(@{
    Name        = 'JWT'
    Placeholder = '<REDACTED:JWT>'
    Pattern     = '\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b'
    Replacement = '<REDACTED:JWT>'
    LineGuard   = $null
})

$rules.Add(@{
    Name        = 'BEARER_TOKEN'
    Placeholder = '<REDACTED:BEARER_TOKEN>'
    Pattern     = '(?i)\b(Bearer\s+)(?!<REDACTED:)([A-Za-z0-9\-._~+/]{12,}=*)'
    Replacement = '${1}<REDACTED:BEARER_TOKEN>'
    LineGuard   = $null
})

$rules.Add(@{
    Name        = 'CONNECTION_STRING'
    Placeholder = '<REDACTED:CONNECTION_STRING>'
    Pattern     = '(?i)\b((?:Password|Pwd)\s*=\s*)(?!<REDACTED:)([^;''"\s\r\n]{4,})'
    Replacement = '${1}<REDACTED:CONNECTION_STRING>'
    LineGuard   = '(?i)(?:Server|Data Source|Initial Catalog|User ID|Uid|Host|Database)\s*='
})

$rules.Add(@{
    Name        = 'LICENSE_KEY'
    Placeholder = '<REDACTED:LICENSE_KEY>'
    Pattern     = '(?i)\b((?:LicenseKey|ProductKey|SerialKey|SerialNumber|ActivationKey|PIDKEY)\s*[:=]\s*[''"]?)(?!<REDACTED:)([A-Za-z0-9]{4,}(?:-[A-Za-z0-9]{4,}){2,4})([''"]?)'
    Replacement = '${1}<REDACTED:LICENSE_KEY>${3}'
    LineGuard   = $null
})

# Unlabeled segmented license/product keys (4-5 chars x 4-5 groups, e.g. FAKE-1234-5678-9012)
# Explicitly avoids 8-4-4-4-12 MSI ProductCode GUIDs.
$rules.Add(@{
    Name        = 'LICENSE_KEY'
    Placeholder = '<REDACTED:LICENSE_KEY>'
    Pattern     = '(?<![A-Za-z0-9\-\{])\b(?=[A-Z0-9-]*[0-9])(?=[A-Z0-9-]*[A-Z])[A-Z0-9]{4,5}(?:-[A-Z0-9]{4,5}){3,4}\b(?![A-Za-z0-9\-\}])'
    Replacement = '<REDACTED:LICENSE_KEY>'
    LineGuard   = $null
})

# Quoted password / secret / API key / token assignments in PowerShell, JSON, XML, CMD, INI
$rules.Add(@{
    Name        = 'PASSWORD'
    Placeholder = '<REDACTED:PASSWORD>'
    Pattern     = '(?i)(\$?[A-Za-z0-9_.-]*(?:Password|Passwd|Pwd|Secret|ApiKey|Api_Key|AccessKey|ClientSecret|AuthToken|PrivateToken)\b[''"]?\s*[:=]\s*[''"])(?!<REDACTED:)([^''"\r\n]{4,})([''"])'
    Replacement = '${1}<REDACTED:PASSWORD>${3}'
    LineGuard   = $null
})

# CLI parameter style: -Password 'secret' or /Password "secret"
$rules.Add(@{
    Name        = 'PASSWORD'
    Placeholder = '<REDACTED:PASSWORD>'
    Pattern     = '(?i)((?:-|/)?(?:Password|Passwd|AdminPassword|ServicePassword|Secret|ApiKey|Token)\s+[''"])(?!<REDACTED:)([^''"\r\n]{4,})([''"])'
    Replacement = '${1}<REDACTED:PASSWORD>${3}'
    LineGuard   = $null
})

# Unquoted INI / key=value secrets (excludes PowerShell $variable references)
$rules.Add(@{
    Name        = 'PASSWORD'
    Placeholder = '<REDACTED:PASSWORD>'
    Pattern     = '(?i)(^\s*[A-Za-z0-9_.-]*(?:Password|Passwd|Pwd|Secret|ApiKey|Api_Key|AccessKey|ClientSecret|AuthToken)\s*[:=]\s*)(?![''"\$]|<REDACTED:)([^\s;''"#\r\n]{4,})'
    Replacement = '${1}<REDACTED:PASSWORD>'
    LineGuard   = $null
})

if ($RedactInternalHosts) {
    $rules.Add(@{
        Name        = 'UNC_PATH'
        Placeholder = '\\<REDACTED:INTERNAL_HOST>\<REDACTED:SHARE>'
        Pattern     = '\\\\(?!<REDACTED:)[A-Za-z0-9][A-Za-z0-9._-]{1,}\\[A-Za-z0-9$._-]+(?:\\[^\s''"`,;)]+)*'
        Replacement = '\\<REDACTED:INTERNAL_HOST>\<REDACTED:SHARE>'
        LineGuard   = $null
    })

    $rules.Add(@{
        Name        = 'INTERNAL_FQDN'
        Placeholder = '<REDACTED:INTERNAL_FQDN>'
        Pattern     = '(?i)\b[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\.(?:corp|local|internal|lan|ad|intra)\b'
        Replacement = '<REDACTED:INTERNAL_FQDN>'
        LineGuard   = $null
    })

    $rules.Add(@{
        Name        = 'PRIVATE_IP'
        Placeholder = '<REDACTED:PRIVATE_IP>'
        Pattern     = '\b(?:10\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)|172\.(?:1[6-9]|2\d|3[0-1])\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)|192\.168\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d))\b'
        Replacement = '<REDACTED:PRIVATE_IP>'
        LineGuard   = $null
    })
}

$textExtensions = @(
    '.ps1', '.psm1', '.psd1', '.cmd', '.bat', '.xml', '.json',
    '.ini', '.txt', '.md', '.csv', '.cfg', '.conf', '.config', '.yml', '.yaml'
)

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$allFiles = @(Get-ChildItem -LiteralPath $resolvedInput -Recurse -File)

$findings = New-Object System.Collections.Generic.List[object]
$ruleCounts = @{}
$filesScanned = 0
$filesModified = 0

foreach ($file in $allFiles) {
    $relPath = Get-NormalizedRelativePath -BasePath $resolvedInput -FullPath $file.FullName
    $destFile = Join-Path -Path $resolvedOutput -ChildPath ($relPath -replace '/', '\')
    $destDir = Split-Path -Path $destFile -Parent
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }

    $ext = $file.Extension.ToLowerInvariant()
    if ($textExtensions -notcontains $ext) {
        Copy-Item -LiteralPath $file.FullName -Destination $destFile -Force
        continue
    }

    $filesScanned++
    $rawContent = [System.IO.File]::ReadAllText($file.FullName)
    $lineSeparator = if ($rawContent.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [regex]::Split($rawContent, "\r?\n")
    $fileWasModified = $false

    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        foreach ($rule in $rules) {
            if ($null -ne $rule.LineGuard -and ($line -notmatch $rule.LineGuard)) {
                continue
            }
            $regex = [regex]::new($rule.Pattern)
            $regexMatches = $regex.Matches($line)
            if ($regexMatches.Count -gt 0) {
                $updatedLine = $regex.Replace($line, $rule.Replacement)
                if ($updatedLine -ne $line) {
                    $line = $updatedLine
                    $fileWasModified = $true
                    for ($m = 0; $m -lt $regexMatches.Count; $m++) {
                        # Never log raw matched text or line content
                        $findings.Add([PSCustomObject]@{
                            File        = $relPath
                            LineNumber  = ($i + 1)
                            Rule        = $rule.Name
                            Placeholder = $rule.Placeholder
                        })
                        if (-not $ruleCounts.ContainsKey($rule.Name)) {
                            $ruleCounts[$rule.Name] = 0
                        }
                        $ruleCounts[$rule.Name]++
                    }
                }
            }
        }
        $lines[$i] = $line
    }

    if ($fileWasModified) {
        $filesModified++
    }

    $scrubbedText = [string]::Join($lineSeparator, $lines)
    [System.IO.File]::WriteAllText($destFile, $scrubbedText, $utf8NoBom)
}

$byRuleObj = [ordered]@{}
foreach ($key in ($ruleCounts.Keys | Sort-Object)) {
    $byRuleObj[$key] = $ruleCounts[$key]
}

$reportObj = [ordered]@{
    GeneratedAtUtc      = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    RedactInternalHosts = $RedactInternalHosts.IsPresent
    Summary             = [ordered]@{
        FilesScanned    = $filesScanned
        FilesModified   = $filesModified
        TotalRedactions = $findings.Count
        ByRule          = $byRuleObj
    }
    Findings            = $findings.ToArray()
}

$jsonPath = Join-Path -Path $resolvedOutput -ChildPath 'redaction-report.json'
$mdPath = Join-Path -Path $resolvedOutput -ChildPath 'redaction-report.md'

$jsonText = ConvertTo-Json -InputObject $reportObj -Depth 10
[System.IO.File]::WriteAllText($jsonPath, $jsonText + [Environment]::NewLine, $utf8NoBom)

$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine('# Secret Redaction Report')
[void]$md.AppendLine('')
[void]$md.AppendLine('> Raw secret values and source line contents are intentionally omitted from this report.')
[void]$md.AppendLine('')
[void]$md.AppendLine("## Summary")
[void]$md.AppendLine('')
[void]$md.AppendLine("- **Generated (UTC)**: $($reportObj.GeneratedAtUtc)")
[void]$md.AppendLine("- **Redact Internal Hosts**: $($reportObj.RedactInternalHosts)")
[void]$md.AppendLine("- **Files Scanned**: $filesScanned")
[void]$md.AppendLine("- **Files Modified**: $filesModified")
[void]$md.AppendLine("- **Total Redactions**: $($findings.Count)")
[void]$md.AppendLine('')
[void]$md.AppendLine('## Redactions by Rule')
[void]$md.AppendLine('')
if ($byRuleObj.Count -gt 0) {
    [void]$md.AppendLine('| Rule | Count |')
    [void]$md.AppendLine('| :--- | ---: |')
    foreach ($k in $byRuleObj.Keys) {
        [void]$md.AppendLine("| ``$k`` | $($byRuleObj[$k]) |")
    }
}
else {
    [void]$md.AppendLine('_No sensitive patterns matched._')
}
[void]$md.AppendLine('')
[void]$md.AppendLine('## Findings Detail')
[void]$md.AppendLine('')
if ($findings.Count -gt 0) {
    [void]$md.AppendLine('| File | Line | Rule | Placeholder |')
    [void]$md.AppendLine('| :--- | ---: | :--- | :--- |')
    foreach ($f in $findings) {
        [void]$md.AppendLine("| ``$($f.File)`` | $($f.LineNumber) | ``$($f.Rule)`` | ``$($f.Placeholder)`` |")
    }
}
else {
    [void]$md.AppendLine('_No findings recorded._')
}

[System.IO.File]::WriteAllText($mdPath, $md.ToString(), $utf8NoBom)

[PSCustomObject]@{
    InputPath          = $resolvedInput
    OutputPath         = $resolvedOutput
    FilesScanned       = $filesScanned
    FilesModified      = $filesModified
    TotalRedactions    = $findings.Count
    RedactionReportJson = $jsonPath
    RedactionReportMd   = $mdPath
}
