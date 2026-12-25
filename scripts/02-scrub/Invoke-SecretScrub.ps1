<#
.SYNOPSIS
    Scrubs secrets and optional internal network identifiers from an extracted packaging corpus.

.DESCRIPTION
    Scans lightweight script and configuration files in InputPath, replaces sensitive values
    (multi-line PEM private keys, license/product keys, hardcoded passwords, ConvertTo-SecureString
    plaintext secrets, mid-line MSI/CLI switches, Azure Storage AccountKey / SAS sig tokens,
    HTTP Basic & Bearer Authorization headers, JWTs, connection strings, and optionally internal
    UNC paths, internal domains/FQDNs, and RFC1918 IP addresses) with syntax-safe REDACTED_*
    placeholders while preserving PowerShell/XML/CMD syntax, safe variable references, and MSI
    ProductCode GUIDs.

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

.PARAMETER InternalDomains
    Optional array of organization-specific internal domain suffixes (e.g., 'contoso.com',
    'corp.example.net') to redact as REDACTED_INTERNAL_FQDN.

.PARAMETER CustomRulesPath
    Optional path to a JSON file defining organization-specific regex rules. Supports either
    a top-level JSON array or an object with a "Rules" array. Each rule requires Name, Pattern,
    and Replacement, with optional Placeholder and LineGuard properties.

.EXAMPLE
    .\Invoke-SecretScrub.ps1 -InputPath .\tmp\01-extracted -OutputPath .\tmp\02-scrubbed -RedactInternalHosts

.EXAMPLE
    .\Invoke-SecretScrub.ps1 -InputPath .\tmp\01-extracted -OutputPath .\tmp\02-scrubbed -InternalDomains @('contoso.com') -CustomRulesPath .\org-rules.json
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
    [switch]$RedactInternalHosts,

    [Parameter(Mandatory = $false)]
    [string[]]$InternalDomains = @(),

    [Parameter(Mandatory = $false)]
    [string]$CustomRulesPath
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

function Add-CompiledRule {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[hashtable]]$RuleList,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Placeholder,
        [Parameter(Mandatory = $true)][string]$Pattern,
        [Parameter(Mandatory = $true)][string]$Replacement,
        [Parameter(Mandatory = $false)][string]$LineGuard = $null
    )
    $regexOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled
    $RuleList.Add(@{
        Name              = $Name
        Placeholder       = $Placeholder
        Pattern           = $Pattern
        Replacement       = $Replacement
        LineGuard         = $LineGuard
        CompiledRegex     = [regex]::new($Pattern, $regexOpts)
        CompiledLineGuard = if (-not [string]::IsNullOrWhiteSpace($LineGuard)) { [regex]::new($LineGuard, $regexOpts) } else { $null }
    })
}

$resolvedInput = (Resolve-Path -LiteralPath $InputPath).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedInput -PathType Container)) {
    throw "InputPath '$InputPath' is not a directory."
}

if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}
$resolvedOutput = (Resolve-Path -LiteralPath $OutputPath).ProviderPath

# Precompiled multi-line PEM private key patterns (handles complete blocks and unterminated blocks)
$compiledOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled
$pemBlockRegex = [regex]::new(
    '(?is)-----BEGIN\s+(?:[A-Z0-9 -]*?)PRIVATE KEY-----.*?-----END\s+(?:[A-Z0-9 -]*?)PRIVATE KEY-----',
    $compiledOpts
)
$pemBeginRegex = [regex]::new(
    '(?i)-----BEGIN\s+(?:[A-Z0-9 -]*?)PRIVATE KEY-----.*$',
    $compiledOpts
)
$pemBodyLineRegex = [regex]::new(
    '^(?i)(?:\s*(?:Proc-Type|DEK-Info)\s*:.*|\s*[A-Za-z0-9+/]{16,}={0,2}\s*)$',
    $compiledOpts
)

# Ordered line-level redaction rules (more specific rules first; regexes compiled once)
$rules = New-Object System.Collections.Generic.List[hashtable]

# JWT tokens
Add-CompiledRule -RuleList $rules `
    -Name 'JWT' `
    -Placeholder 'REDACTED_JWT' `
    -Pattern '\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b' `
    -Replacement 'REDACTED_JWT'

# HTTP Authorization: Bearer <token>
Add-CompiledRule -RuleList $rules `
    -Name 'BEARER_TOKEN' `
    -Placeholder 'REDACTED_BEARER_TOKEN' `
    -Pattern '(?i)\b(Bearer\s+)(?!REDACTED_|\$)([A-Za-z0-9\-._~+/]{12,}=*)' `
    -Replacement '${1}REDACTED_BEARER_TOKEN'

# HTTP Authorization: Basic <base64>
Add-CompiledRule -RuleList $rules `
    -Name 'BASIC_AUTH' `
    -Placeholder 'REDACTED_BASIC_AUTH' `
    -Pattern '(?i)\b(Authorization[''"]?\]?\s*[:=]\s*[''"]?Basic\s+)(?!REDACTED_|\$)([A-Za-z0-9+/]{8,}={0,2})' `
    -Replacement '${1}REDACTED_BASIC_AUTH'

# Azure Storage AccountKey
Add-CompiledRule -RuleList $rules `
    -Name 'AZURE_STORAGE_KEY' `
    -Placeholder 'REDACTED_AZURE_STORAGE_KEY' `
    -Pattern '(?i)\b(AccountKey\s*=\s*)(?!REDACTED_|\$)([A-Za-z0-9+/]{20,}={0,2})' `
    -Replacement '${1}REDACTED_AZURE_STORAGE_KEY'

# Azure SAS signature query parameter
Add-CompiledRule -RuleList $rules `
    -Name 'AZURE_SAS_TOKEN' `
    -Placeholder 'REDACTED_AZURE_SAS_TOKEN' `
    -Pattern '(?i)([?&]sig=)(?!REDACTED_|\$)([A-Za-z0-9%+/=_-]{16,})' `
    -Replacement '${1}REDACTED_AZURE_SAS_TOKEN'

# Database connection string passwords
Add-CompiledRule -RuleList $rules `
    -Name 'CONNECTION_STRING' `
    -Placeholder 'REDACTED_CONNECTION_STRING' `
    -Pattern '(?i)\b((?:Password|Pwd)\s*=\s*)(?!REDACTED_|\$)([^;''"\s\r\n]{4,})' `
    -Replacement '${1}REDACTED_CONNECTION_STRING' `
    -LineGuard '(?i)(?:Server|Data Source|Initial Catalog|User ID|Uid|Host|Database)\s*='

# PowerShell ConvertTo-SecureString '<secret>' -AsPlainText (single-quoted literal)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)(\bConvertTo-SecureString\s+(?:-[A-Za-z]+\s+)*(?:-String\s+)?'')(?!REDACTED_)([^''\r\n]+)('')' `
    -Replacement '${1}REDACTED_PASSWORD${3}' `
    -LineGuard '(?i)\bConvertTo-SecureString\b.*-AsPlainText\b'

# PowerShell ConvertTo-SecureString "<secret>" -AsPlainText (double-quoted, skips pure $var / $env:VAR references)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)(\bConvertTo-SecureString\s+(?:-[A-Za-z]+\s+)*(?:-String\s+)?")(?!REDACTED_|\$(?:\{?[A-Za-z_][A-Za-z0-9_:.-]*\}?|\([^)]*\))")([^"\r\n]+)(")' `
    -Replacement '${1}REDACTED_PASSWORD${3}' `
    -LineGuard '(?i)\bConvertTo-SecureString\b.*-AsPlainText\b'

# Labeled segmented license / product keys
Add-CompiledRule -RuleList $rules `
    -Name 'LICENSE_KEY' `
    -Placeholder 'REDACTED_LICENSE_KEY' `
    -Pattern '(?i)\b((?:LicenseKey|ProductKey|SerialKey|SerialNumber|ActivationKey|PIDKEY)\s*[:=]\s*[''"]?)(?!REDACTED_|\$)([A-Za-z0-9]{4,}(?:-[A-Za-z0-9]{4,}){2,4})([''"]?)' `
    -Replacement '${1}REDACTED_LICENSE_KEY${3}'

# Unlabeled segmented license/product keys (4-5 chars x 4-5 groups, e.g. FAKE-1234-5678-9012)
# Explicitly avoids 8-4-4-4-12 MSI ProductCode GUIDs.
Add-CompiledRule -RuleList $rules `
    -Name 'LICENSE_KEY' `
    -Placeholder 'REDACTED_LICENSE_KEY' `
    -Pattern '(?<![A-Za-z0-9\-\{])\b(?=[A-Z0-9-]*[0-9])(?=[A-Z0-9-]*[A-Z])[A-Z0-9]{4,5}(?:-[A-Z0-9]{4,5}){3,4}\b(?![A-Za-z0-9\-\}])' `
    -Replacement 'REDACTED_LICENSE_KEY'

# Unquoted mid-line MSI / CLI license/product key switches (e.g., PIDKEY=ABCD1234EFGH, skips $var)
Add-CompiledRule -RuleList $rules `
    -Name 'LICENSE_KEY' `
    -Placeholder 'REDACTED_LICENSE_KEY' `
    -Pattern '(?i)((?:^|[\s/"''-])(?:LicenseKey|ProductKey|SerialKey|SerialNumber|ActivationKey|PIDKEY)\s*=\s*)(?![''"\$]|REDACTED_)([^\s;''"#\r\n<>]{4,})' `
    -Replacement '${1}REDACTED_LICENSE_KEY'

# Single-quoted password / secret / API key / token assignments
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)(\$?[A-Za-z0-9_.-]*(?:Password|Passwd|Pwd|Secret|ApiKey|Api_Key|AccessKey|ClientSecret|AuthToken|PrivateToken)\b''?\s*[:=]\s*'')(?!REDACTED_)([^''\r\n]{4,})('')' `
    -Replacement '${1}REDACTED_PASSWORD${3}'

# Double-quoted password / secret / API key / token assignments (skips safe "$env:VAR" / "$Var" / "$(...)" references)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)(\$?[A-Za-z0-9_.-]*(?:Password|Passwd|Pwd|Secret|ApiKey|Api_Key|AccessKey|ClientSecret|AuthToken|PrivateToken)\b"?\s*[:=]\s*")(?!REDACTED_|\$(?:\{?[A-Za-z_][A-Za-z0-9_:.-]*\}?|\([^)]*\))")([^"\r\n]{4,})(")' `
    -Replacement '${1}REDACTED_PASSWORD${3}'

# CLI parameter style: -Password 'secret' or /Password "secret" (skips pure $var in double quotes)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)((?:-|/)?(?:Password|Passwd|AdminPassword|ServicePassword|Secret|ApiKey|Token)\s+'')(?!REDACTED_)([^''\r\n]{4,})('')' `
    -Replacement '${1}REDACTED_PASSWORD${3}'

Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)((?:-|/)?(?:Password|Passwd|AdminPassword|ServicePassword|Secret|ApiKey|Token)\s+")(?!REDACTED_|\$(?:\{?[A-Za-z_][A-Za-z0-9_:.-]*\}?|\([^)]*\))")([^"\r\n]{4,})(")' `
    -Replacement '${1}REDACTED_PASSWORD${3}'

# Unquoted INI / YAML start-of-line secrets (excludes PowerShell $variable references)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)(^\s*[A-Za-z0-9_.-]*(?:Password|Passwd|Pwd|Secret|ApiKey|Api_Key|AccessKey|ClientSecret|AuthToken|PrivateToken)\s*[:=]\s*)(?![''"\$]|REDACTED_)([^\s;''"#\r\n<>]{4,})' `
    -Replacement '${1}REDACTED_PASSWORD'

# Unquoted mid-line MSI / CLI password switches (e.g., PASSWORD=Secret123, sc.exe config Svc password= Secret123)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)((?:[\s/"''-])[A-Za-z0-9_.-]*(?:Password|Passwd|Pwd|Secret|ApiKey|Api_Key|AccessKey|ClientSecret|AuthToken|PrivateToken)\s*=\s*)(?![''"\$]|REDACTED_)([^\s;''"#\r\n<>]{4,})' `
    -Replacement '${1}REDACTED_PASSWORD'

# XML element secrets (e.g. <Password>Secret123!</Password>)
Add-CompiledRule -RuleList $rules `
    -Name 'PASSWORD' `
    -Placeholder 'REDACTED_PASSWORD' `
    -Pattern '(?i)(<[A-Za-z0-9_.-]*(?:Password|Passwd|Secret|ApiKey|Api_Key|AuthToken)>)(?!REDACTED_|\$)([^<\r\n]{4,})(</[A-Za-z0-9_.-]*(?:Password|Passwd|Secret|ApiKey|Api_Key|AuthToken)>)' `
    -Replacement '${1}REDACTED_PASSWORD${3}'

if ($RedactInternalHosts) {
    Add-CompiledRule -RuleList $rules `
        -Name 'UNC_PATH' `
        -Placeholder 'REDACTED_UNC_PATH' `
        -Pattern '\\\\(?!REDACTED_)[A-Za-z0-9][A-Za-z0-9._-]{1,}\\[A-Za-z0-9$._-]+(?:\\[^\s''"`,;)]+)*' `
        -Replacement 'REDACTED_UNC_PATH'

    Add-CompiledRule -RuleList $rules `
        -Name 'INTERNAL_FQDN' `
        -Placeholder 'REDACTED_INTERNAL_FQDN' `
        -Pattern '(?i)\b[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\.(?:corp|local|internal|lan|ad|intra)\b' `
        -Replacement 'REDACTED_INTERNAL_FQDN'

    Add-CompiledRule -RuleList $rules `
        -Name 'PRIVATE_IP' `
        -Placeholder 'REDACTED_PRIVATE_IP' `
        -Pattern '\b(?:10\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)|172\.(?:1[6-9]|2\d|3[0-1])\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)|192\.168\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d))\b' `
        -Replacement 'REDACTED_PRIVATE_IP'
}

# Custom internal domain suffixes
$cleanedDomains = @($InternalDomains | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim().TrimStart('.') } | Select-Object -Unique)
if ($cleanedDomains.Count -gt 0) {
    $escapedDomains = @($cleanedDomains | ForEach-Object { [regex]::Escape($_) }) -join '|'
    Add-CompiledRule -RuleList $rules `
        -Name 'INTERNAL_FQDN' `
        -Placeholder 'REDACTED_INTERNAL_FQDN' `
        -Pattern "(?i)\b(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:$escapedDomains)\b" `
        -Replacement 'REDACTED_INTERNAL_FQDN'
}

# Load optional organization-specific custom rules JSON
$customRulesLoaded = 0
if (-not [string]::IsNullOrWhiteSpace($CustomRulesPath)) {
    if (-not (Test-Path -LiteralPath $CustomRulesPath -PathType Leaf)) {
        throw "CustomRulesPath '$CustomRulesPath' does not exist."
    }
    $customJson = Get-Content -LiteralPath $CustomRulesPath -Raw | ConvertFrom-Json
    $customList = if ($customJson -is [System.Array]) {
        $customJson
    }
    elseif ($null -ne $customJson.PSObject.Properties['Rules']) {
        @($customJson.Rules)
    }
    else {
        @($customJson)
    }

    foreach ($cr in $customList) {
        if ($null -eq $cr) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$cr.Name) -or [string]::IsNullOrWhiteSpace([string]$cr.Pattern) -or $null -eq $cr.PSObject.Properties['Replacement']) {
            throw "Invalid custom rule in '$CustomRulesPath': every rule must define Name, Pattern, and Replacement."
        }
        $crPlaceholder = if ($null -ne $cr.PSObject.Properties['Placeholder'] -and -not [string]::IsNullOrWhiteSpace([string]$cr.Placeholder)) {
            [string]$cr.Placeholder
        }
        else {
            "REDACTED_$($cr.Name.ToUpperInvariant())"
        }
        $crLineGuard = if ($null -ne $cr.PSObject.Properties['LineGuard'] -and -not [string]::IsNullOrWhiteSpace([string]$cr.LineGuard)) {
            [string]$cr.LineGuard
        }
        else {
            $null
        }
        Add-CompiledRule -RuleList $rules `
            -Name ([string]$cr.Name) `
            -Placeholder $crPlaceholder `
            -Pattern ([string]$cr.Pattern) `
            -Replacement ([string]$cr.Replacement) `
            -LineGuard $crLineGuard
        $customRulesLoaded++
    }
}

$textExtensions = @(
    '.ps1', '.psm1', '.psd1', '.cmd', '.bat', '.xml', '.json',
    '.ini', '.txt', '.md', '.csv', '.cfg', '.conf', '.config', '.yml', '.yaml', '.pem', '.key'
)
$psBomExtensions = @('.ps1', '.psm1', '.psd1')

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8WithBom = New-Object System.Text.UTF8Encoding($true)
$allFiles = @(Get-ChildItem -LiteralPath $resolvedInput -Recurse -File)

$findings = New-Object System.Collections.Generic.List[object]
$ruleCounts = @{}
$filesScanned = 0
$filesModified = 0

function Add-RedactionFinding {
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [Parameter(Mandatory = $true)][int]$LineNumber,
        [Parameter(Mandatory = $true)][string]$Rule,
        [Parameter(Mandatory = $true)][string]$Placeholder
    )
    # Never log raw matched text or source line content
    $findings.Add([PSCustomObject]@{
        File        = $File
        LineNumber  = $LineNumber
        Rule        = $Rule
        Placeholder = $Placeholder
    })
    if (-not $ruleCounts.ContainsKey($Rule)) {
        $ruleCounts[$Rule] = 0
    }
    $ruleCounts[$Rule]++
}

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
    $fileWasModified = $false

    # Stage A: Multi-line PEM private key blocks (BEGIN ... PRIVATE KEY through END ... PRIVATE KEY)
    $pemMatches = $pemBlockRegex.Matches($rawContent)
    if ($pemMatches.Count -gt 0) {
        foreach ($pm in $pemMatches) {
            $prefixText = $rawContent.Substring(0, $pm.Index)
            $startLine = ([regex]::Matches($prefixText, "\n").Count) + 1
            Add-RedactionFinding -File $relPath -LineNumber $startLine -Rule 'PRIVATE_KEY' -Placeholder 'REDACTED_PRIVATE_KEY'
        }
        $rawContent = $pemBlockRegex.Replace($rawContent, 'REDACTED_PRIVATE_KEY')
        $fileWasModified = $true
    }

    # Stage B: Line-by-line precompiled regex scrubbing + unterminated PEM key handling
    $lines = [regex]::Split($rawContent, "\r?\n")
    $inUnterminatedPem = $false

    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]

        if ($inUnterminatedPem) {
            if ($pemBodyLineRegex.IsMatch($line)) {
                $lines[$i] = ''
                $fileWasModified = $true
                continue
            }
            $inUnterminatedPem = $false
        }

        if ($pemBeginRegex.IsMatch($line)) {
            $line = $pemBeginRegex.Replace($line, 'REDACTED_PRIVATE_KEY')
            $fileWasModified = $true
            $inUnterminatedPem = $true
            Add-RedactionFinding -File $relPath -LineNumber ($i + 1) -Rule 'PRIVATE_KEY' -Placeholder 'REDACTED_PRIVATE_KEY'
            $lines[$i] = $line
            continue
        }

        foreach ($rule in $rules) {
            if ($null -ne $rule.CompiledLineGuard -and (-not $rule.CompiledLineGuard.IsMatch($line))) {
                continue
            }
            $regexMatches = $rule.CompiledRegex.Matches($line)
            if ($regexMatches.Count -gt 0) {
                $updatedLine = $rule.CompiledRegex.Replace($line, $rule.Replacement)
                if ($updatedLine -ne $line) {
                    $line = $updatedLine
                    $fileWasModified = $true
                    for ($m = 0; $m -lt $regexMatches.Count; $m++) {
                        Add-RedactionFinding -File $relPath -LineNumber ($i + 1) -Rule $rule.Name -Placeholder $rule.Placeholder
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
    $outEncoding = if ($psBomExtensions -contains $ext) { $utf8WithBom } else { $utf8NoBom }
    [System.IO.File]::WriteAllText($destFile, $scrubbedText, $outEncoding)
}

$byRuleObj = [ordered]@{}
foreach ($key in ($ruleCounts.Keys | Sort-Object)) {
    $byRuleObj[$key] = $ruleCounts[$key]
}

$reportObj = [ordered]@{
    GeneratedAtUtc      = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    RedactInternalHosts = $RedactInternalHosts.IsPresent
    InternalDomains     = $cleanedDomains
    CustomRulesLoaded   = $customRulesLoaded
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
[void]$md.AppendLine('## Summary')
[void]$md.AppendLine('')
[void]$md.AppendLine("- **Generated (UTC)**: $($reportObj.GeneratedAtUtc)")
[void]$md.AppendLine("- **Redact Internal Hosts**: $($reportObj.RedactInternalHosts)")
[void]$md.AppendLine("- **Internal Domains Configured**: $($cleanedDomains.Count)")
[void]$md.AppendLine("- **Custom Rules Loaded**: $customRulesLoaded")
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
    InputPath           = $resolvedInput
    OutputPath          = $resolvedOutput
    FilesScanned        = $filesScanned
    FilesModified       = $filesModified
    TotalRedactions     = $findings.Count
    CustomRulesLoaded   = $customRulesLoaded
    RedactionReportJson = $jsonPath
    RedactionReportMd   = $mdPath
}
