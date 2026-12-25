<#
.SYNOPSIS
    Performs PowerShell AST static analysis across a scrubbed packaging corpus.

.DESCRIPTION
    Uses [System.Management.Automation.Language.Parser]::ParseFile to analyze a reference
    packaging template and all .ps1/.psm1 scripts in a package corpus.

    Produces audit-report.json and audit-report.md containing:
      1. Every function defined in the reference template vs. exact call counts and calling
         packages (clearly separating active functions vs. unused/dead functions).
      2. Template drift detection via SHA-256 comparison of local template copies against
         the reference template.
      3. Registry paths written, read, deleted, or referenced across packages.
      4. Installer invocation patterns and heuristic automation-readiness tiers
         (Tier-A-Simple, Tier-B-Moderate, Tier-C-Complex) per package.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER CorpusPath
    Path to the scrubbed package corpus root directory.

.PARAMETER TemplateFileName
    File name of the legacy template to audit (default: LegacyTemplate.ps1).
    Used to locate the reference template (when -TemplatePath is omitted) and to find
    local template copies across packages for drift detection.

.PARAMETER TemplatePath
    Optional explicit path to the canonical reference template file. If omitted, the script
    searches CorpusPath for a root-level or first matching TemplateFileName.

.PARAMETER OutputPath
    Directory where audit-report.json and audit-report.md will be written.

.EXAMPLE
    .\Invoke-TemplateAstAudit.ps1 -CorpusPath .\tmp\02-scrubbed -TemplateFileName LegacyTemplate.ps1 -OutputPath .\tmp\03-audit

.EXAMPLE
    .\Invoke-TemplateAstAudit.ps1 -CorpusPath .\tmp\02-scrubbed -TemplatePath .\tmp\02-scrubbed\LegacyTemplate.ps1 -OutputPath .\tmp\03-audit
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$CorpusPath,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$TemplateFileName = 'LegacyTemplate.ps1',

    [Parameter(Mandatory = $false)]
    [string]$TemplatePath,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath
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

function Get-RegistryOperationKind {
    param([Parameter(Mandatory = $true)][string]$CommandName)
    switch -Regex ($CommandName.ToLowerInvariant()) {
        '^(set-itemproperty|new-itemproperty|new-item|set-registrykey|set-appregistrytattoo)$' { return 'Write' }
        '^(remove-itemproperty|remove-item|remove-registrykey|remove-appregistrytattoo)$'      { return 'Delete' }
        '^(get-itemproperty|get-itempropertyvalue|get-item|test-path|get-registrykey)$'        { return 'Read' }
        default { return 'Reference' }
    }
}

$resolvedCorpus = (Resolve-Path -LiteralPath $CorpusPath).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedCorpus -PathType Container)) {
    throw "CorpusPath '$CorpusPath' is not a directory."
}

if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}
$resolvedOutput = (Resolve-Path -LiteralPath $OutputPath).ProviderPath

# Locate canonical reference template
$resolvedTemplate = $null
if (-not [string]::IsNullOrWhiteSpace($TemplatePath)) {
    $resolvedTemplate = (Resolve-Path -LiteralPath $TemplatePath).ProviderPath
    $TemplateFileName = [System.IO.Path]::GetFileName($resolvedTemplate)
}
else {
    $rootCandidate = Join-Path -Path $resolvedCorpus -ChildPath $TemplateFileName
    if (Test-Path -LiteralPath $rootCandidate -PathType Leaf) {
        $resolvedTemplate = (Resolve-Path -LiteralPath $rootCandidate).ProviderPath
    }
    else {
        $found = @(Get-ChildItem -LiteralPath $resolvedCorpus -Recurse -File -Filter $TemplateFileName | Select-Object -First 1)
        if ($found.Count -gt 0) {
            $resolvedTemplate = $found[0].FullName
        }
    }
}

if ([string]::IsNullOrWhiteSpace($resolvedTemplate) -or -not (Test-Path -LiteralPath $resolvedTemplate -PathType Leaf)) {
    throw "Could not locate reference template '$TemplateFileName' under '$resolvedCorpus'."
}

$refRelPath = Get-NormalizedRelativePath -BasePath $resolvedCorpus -FullPath $resolvedTemplate
$refSha256 = (Get-FileHash -LiteralPath $resolvedTemplate -Algorithm SHA256).Hash.ToUpperInvariant()

# Parse reference template AST to extract all defined functions
$refTokens = $null
$refErrors = $null
$refAst = [System.Management.Automation.Language.Parser]::ParseFile($resolvedTemplate, [ref]$refTokens, [ref]$refErrors)

$parseErrors = New-Object System.Collections.Generic.List[object]
if ($refErrors -and $refErrors.Count -gt 0) {
    foreach ($err in $refErrors) {
        $parseErrors.Add([PSCustomObject]@{
            RelativePath = $refRelPath
            LineNumber   = $err.Extent.StartLineNumber
            Message      = $err.Message
        })
    }
}

$templateFuncDefs = @($refAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $true))

$functionStats = [ordered]@{}
foreach ($fn in $templateFuncDefs) {
    if (-not $functionStats.Contains($fn.Name)) {
        $functionStats[$fn.Name] = @{
            FunctionName    = $fn.Name
            CallCount       = 0
            CallingPackages = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            CallingFiles    = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        }
    }
}

# Build case-insensitive lookup map for template function names
$funcNameLookup = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($fnName in $functionStats.Keys) {
    $funcNameLookup[$fnName] = $fnName
}

$allPsFiles = @(Get-ChildItem -LiteralPath $resolvedCorpus -Recurse -File | Where-Object {
    $_.Extension -ieq '.ps1' -or $_.Extension -ieq '.psm1'
})

$installerCommands = @(
    'msiexec', 'msiexec.exe', 'start-process',
    'execute-process', 'execute-msi',
    'start-adtprocess', 'start-adtmsiprocess',
    'invoke-msiinstall', 'invoke-exeinstall'
)

$registryPathPattern = '(?i)(?:HKLM:|HKCU:|HKCR:|HKU:|HKCC:|Registry::|HKEY_LOCAL_MACHINE\\|HKEY_CURRENT_USER\\|HKEY_CLASSES_ROOT\\)[^\s''"`]+'
$serviceCommands = @('new-service', 'set-service', 'stop-service', 'start-service', 'restart-service', 'sc.exe', 'sc', 'register-scheduledtask', 'schtasks', 'schtasks.exe')

$templateDriftList = New-Object System.Collections.Generic.List[object]
$registryOps = New-Object System.Collections.Generic.List[object]
$packageMap = @{}

function Initialize-PackageEntry {
    param([string]$PkgName)
    if (-not $packageMap.ContainsKey($PkgName)) {
        $packageMap[$PkgName] = @{
            PackageName         = $PkgName
            Scripts             = New-Object System.Collections.Generic.List[string]
            InstallerPatterns   = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            InstallerCallCount  = 0
            RegistryPaths       = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            TemplateDriftStatus = 'None'
            HasHkcu             = $false
            HasServiceOrTask    = $false
            HasRawStartProcess  = $false
            HasRegExe           = $false
            HasCustomRegWrite   = $false
            HasConfigMutation   = $false
            HasTransform        = $false
        }
    }
    return $packageMap[$PkgName]
}

# Also inspect non-PS files per package (e.g. .ini/.xml/.json config files) for config complexity signals
$nonPsFiles = @(Get-ChildItem -LiteralPath $resolvedCorpus -Recurse -File | Where-Object {
    $_.Extension -in @('.ini', '.xml', '.json', '.cfg', '.conf') -and $_.Name -notin @('redaction-report.json', 'audit-report.json')
})
foreach ($cfgFile in $nonPsFiles) {
    $cfgRel = Get-NormalizedRelativePath -BasePath $resolvedCorpus -FullPath $cfgFile.FullName
    $cfgPkg = Get-LogicalPackageName -RelativePath $cfgRel
    if ($cfgPkg -ne '(Root)') {
        $pEntry = Initialize-PackageEntry -PkgName $cfgPkg
        $pEntry.HasConfigMutation = $true
    }
}

$totalScriptsParsed = 0

foreach ($file in $allPsFiles) {
    $relPath = Get-NormalizedRelativePath -BasePath $resolvedCorpus -FullPath $file.FullName
    $pkgName = Get-LogicalPackageName -RelativePath $relPath
    $isRefTemplate = [string]::Equals($file.FullName, $resolvedTemplate, [System.StringComparison]::OrdinalIgnoreCase)
    $isTemplateCopy = (-not $isRefTemplate) -and [string]::Equals($file.Name, $TemplateFileName, [System.StringComparison]::OrdinalIgnoreCase)

    if ($isTemplateCopy) {
        $copySha = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToUpperInvariant()
        $matchesRef = [string]::Equals($copySha, $refSha256, [System.StringComparison]::OrdinalIgnoreCase)
        $driftStatus = if ($matchesRef) { 'Identical' } else { 'Drifted' }

        $templateDriftList.Add([PSCustomObject]@{
            PackageName      = $pkgName
            RelativePath     = $relPath
            Sha256           = $copySha
            MatchesReference = $matchesRef
            DriftStatus      = $driftStatus
        })

        if ($pkgName -ne '(Root)') {
            $pkgEntry = Initialize-PackageEntry -PkgName $pkgName
            $pkgEntry.TemplateDriftStatus = $driftStatus
        }
        continue
    }

    if ($isRefTemplate) {
        continue
    }

    # Parse package script AST
    $totalScriptsParsed++
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)

    if ($errors -and $errors.Count -gt 0) {
        foreach ($err in $errors) {
            $parseErrors.Add([PSCustomObject]@{
                RelativePath = $relPath
                LineNumber   = $err.Extent.StartLineNumber
                Message      = $err.Message
            })
        }
    }

    $pkgEntry = $null
    if ($pkgName -ne '(Root)') {
        $pkgEntry = Initialize-PackageEntry -PkgName $pkgName
        $pkgEntry.Scripts.Add($relPath)
    }

    # Analyze all CommandAst invocations
    $commands = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst]
    }, $true))

    $seenRegKeysInFile = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($cmd in $commands) {
        $cmdName = $cmd.GetCommandName()
        if ([string]::IsNullOrWhiteSpace($cmdName)) {
            continue
        }

        # 1. Template function usage counting
        if ($funcNameLookup.ContainsKey($cmdName)) {
            $canonicalName = $funcNameLookup[$cmdName]
            $stat = $functionStats[$canonicalName]
            $stat.CallCount++
            [void]$stat.CallingPackages.Add($pkgName)
            [void]$stat.CallingFiles.Add($relPath)
        }

        $lowerCmd = $cmdName.ToLowerInvariant()
        $cmdExtentText = $cmd.Extent.Text

        # 2. Installer invocation patterns
        if ($installerCommands -contains $lowerCmd) {
            if ($null -ne $pkgEntry) {
                [void]$pkgEntry.InstallerPatterns.Add($cmdName)
                $pkgEntry.InstallerCallCount++
                if ($lowerCmd -eq 'start-process' -or $lowerCmd -eq 'msiexec' -or $lowerCmd -eq 'msiexec.exe') {
                    $pkgEntry.HasRawStartProcess = $true
                }
                if ($cmdExtentText -match '(?i)TRANSFORMS=|\.mst\b') {
                    $pkgEntry.HasTransform = $true
                }
            }
        }

        # 3. Service / scheduled task signals
        if ($serviceCommands -contains $lowerCmd) {
            if ($null -ne $pkgEntry) {
                $pkgEntry.HasServiceOrTask = $true
            }
        }

        # 4. Registry operations via PowerShell cmdlets, wrapper helpers, or reg.exe
        $isRegExe = ($lowerCmd -eq 'reg' -or $lowerCmd -eq 'reg.exe')
        $isRegCmd = $lowerCmd -in @(
            'set-itemproperty', 'new-itemproperty', 'get-itemproperty', 'get-itempropertyvalue',
            'remove-itemproperty', 'new-item', 'remove-item', 'test-path',
            'set-registrykey', 'remove-registrykey', 'get-registrykey',
            'set-appregistrytattoo', 'remove-appregistrytattoo'
        )

        if ($isRegExe -or $isRegCmd) {
            $opKind = Get-RegistryOperationKind -CommandName $cmdName
            if ($isRegExe) {
                if ($null -ne $pkgEntry) { $pkgEntry.HasRegExe = $true }
                if ($cmdExtentText -match '(?i)\breg(?:\.exe)?\s+add\b') { $opKind = 'Write' }
                elseif ($cmdExtentText -match '(?i)\breg(?:\.exe)?\s+delete\b') { $opKind = 'Delete' }
                elseif ($cmdExtentText -match '(?i)\breg(?:\.exe)?\s+query\b') { $opKind = 'Read' }
            }

            # Check string arguments inside this command for registry paths
            $strNodes = @($cmd.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst]
            }, $true))

            foreach ($sn in $strNodes) {
                $val = $sn.Value
                if ($val -match $registryPathPattern) {
                    $matchedPath = $Matches[0]
                    $dedupKey = "$($cmd.Extent.StartLineNumber)|$cmdName|$matchedPath"
                    if ($seenRegKeysInFile.Add($dedupKey)) {
                        $registryOps.Add([PSCustomObject]@{
                            PackageName  = $pkgName
                            RelativePath = $relPath
                            LineNumber   = $cmd.Extent.StartLineNumber
                            Operation    = $opKind
                            Command      = $cmdName
                            RegistryPath = $matchedPath
                        })
                    }
                    if ($null -ne $pkgEntry) {
                        [void]$pkgEntry.RegistryPaths.Add($matchedPath)
                        if ($matchedPath -match '(?i)^(HKCU:|HKEY_CURRENT_USER\\)') {
                            $pkgEntry.HasHkcu = $true
                        }
                        if ($opKind -eq 'Write' -and $lowerCmd -notin @('set-appregistrytattoo')) {
                            $pkgEntry.HasCustomRegWrite = $true
                        }
                    }
                }
            }
        }
    }

    # Also capture standalone registry path string literals (e.g., assigned to a variable like $TattooPath = 'HKLM:\...')
    $allStringNodes = @($ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
        $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst]
    }, $true))

    foreach ($sn in $allStringNodes) {
        $val = $sn.Value
        if ($val -match $registryPathPattern) {
            $matchedPath = $Matches[0]
            $lineNum = $sn.Extent.StartLineNumber
            # Only add as Reference if not already captured on that line by a command
            $alreadyOnLine = $false
            foreach ($k in $seenRegKeysInFile) {
                if ($k.StartsWith("$lineNum|") -and $k.EndsWith("|$matchedPath")) {
                    $alreadyOnLine = $true
                    break
                }
            }
            if (-not $alreadyOnLine) {
                $dedupKey = "$lineNum|VariableOrLiteral|$matchedPath"
                if ($seenRegKeysInFile.Add($dedupKey)) {
                    $registryOps.Add([PSCustomObject]@{
                        PackageName  = $pkgName
                        RelativePath = $relPath
                        LineNumber   = $lineNum
                        Operation    = 'Reference'
                        Command      = 'Literal'
                        RegistryPath = $matchedPath
                    })
                }
            }
            if ($null -ne $pkgEntry) {
                [void]$pkgEntry.RegistryPaths.Add($matchedPath)
                if ($matchedPath -match '(?i)^(HKCU:|HKEY_CURRENT_USER\\)') {
                    $pkgEntry.HasHkcu = $true
                }
            }
        }
    }
}

# Build active vs. unused function lists
$activeFunctions = New-Object System.Collections.Generic.List[object]
$unusedFunctions = New-Object System.Collections.Generic.List[object]

foreach ($fnName in $functionStats.Keys) {
    $s = $functionStats[$fnName]
    $entry = [PSCustomObject]@{
        FunctionName    = $s.FunctionName
        CallCount       = $s.CallCount
        Status          = if ($s.CallCount -gt 0) { 'Active' } else { 'Unused' }
        CallingPackages = @($s.CallingPackages | Sort-Object)
        CallingFiles    = @($s.CallingFiles | Sort-Object)
    }
    if ($s.CallCount -gt 0) {
        $activeFunctions.Add($entry)
    }
    else {
        $unusedFunctions.Add($entry)
    }
}

# Compute heuristic automation readiness tier per package
$packageSummaries = New-Object System.Collections.Generic.List[object]
$tierCounts = [ordered]@{
    'Tier-A-Simple'   = 0
    'Tier-B-Moderate' = 0
    'Tier-C-Complex'  = 0
}

foreach ($pkgName in ($packageMap.Keys | Sort-Object)) {
    $p = $packageMap[$pkgName]
    $signals = New-Object System.Collections.Generic.List[string]
    $score = 0

    if ($p.TemplateDriftStatus -eq 'Drifted') {
        $signals.Add('Drifted local template copy')
        $score += 3
    }
    if ($p.HasHkcu) {
        $signals.Add('User-context (HKCU) registry interaction')
        $score += 2
    }
    if ($p.HasServiceOrTask) {
        $signals.Add('Windows Service or Scheduled Task manipulation')
        $score += 2
    }
    if ($p.HasRawStartProcess) {
        $signals.Add('Direct Start-Process / msiexec outside wrapper')
        $score += 1
    }
    if ($p.HasRegExe) {
        $signals.Add('Direct reg.exe invocation')
        $score += 2
    }
    if ($p.HasCustomRegWrite) {
        $signals.Add('Custom registry mutation beyond standard tattoo')
        $score += 1
    }
    if ($p.HasConfigMutation) {
        $signals.Add('Bundled configuration files (.ini/.xml/.json)')
        $score += 1
    }
    if ($p.InstallerPatterns.Count -gt 1 -or $p.InstallerCallCount -gt 2) {
        $signals.Add("Multiple installer invocations ($($p.InstallerCallCount))")
        $score += 2
    }
    if ($p.InstallerPatterns.Contains('Invoke-ExeInstall')) {
        $signals.Add('EXE installer (custom silent switches)')
        $score += 1
    }

    $tier = if ($score -ge 4) {
        'Tier-C-Complex'
    }
    elseif ($score -ge 1) {
        'Tier-B-Moderate'
    }
    else {
        'Tier-A-Simple'
    }

    $tierCounts[$tier]++

    $reasoning = if ($signals.Count -eq 0) {
        'Standard single-installer wrapper pattern with no template drift or host-state complexity.'
    }
    else {
        "Complexity score $score driven by: " + ($signals -join '; ') + '.'
    }

    $packageSummaries.Add([PSCustomObject]@{
        PackageName         = $p.PackageName
        Scripts             = @($p.Scripts | Sort-Object)
        InstallerPatterns   = @($p.InstallerPatterns | Sort-Object)
        RegistryPaths       = @($p.RegistryPaths | Sort-Object)
        TemplateDriftStatus = $p.TemplateDriftStatus
        ComplexitySignals   = $signals.ToArray()
        ComplexityScore     = $score
        ReadinessTier       = $tier
        Reasoning           = $reasoning
    })
}

$driftedCount = @($templateDriftList | Where-Object { -not $_.MatchesReference }).Count

$auditReport = [ordered]@{
    GeneratedAtUtc    = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    ReferenceTemplate = [ordered]@{
        RelativePath          = $refRelPath
        FileName              = $TemplateFileName
        Sha256                = $refSha256
        TotalFunctionsDefined = $functionStats.Count
    }
    Summary           = [ordered]@{
        TotalPackagesAnalyzed = $packageSummaries.Count
        TotalScriptsParsed    = $totalScriptsParsed
        ParseErrorCount       = $parseErrors.Count
        ActiveFunctionCount   = $activeFunctions.Count
        UnusedFunctionCount   = $unusedFunctions.Count
        TemplateCopiesFound   = $templateDriftList.Count
        DriftedTemplateCount  = $driftedCount
        TierCounts            = $tierCounts
    }
    TemplateFunctions = [ordered]@{
        Active = @($activeFunctions | Sort-Object -Property CallCount -Descending)
        Unused = @($unusedFunctions | Sort-Object -Property FunctionName)
    }
    TemplateDrift     = @($templateDriftList | Sort-Object -Property RelativePath)
    RegistryOperations = @($registryOps | Sort-Object -Property RelativePath, LineNumber)
    Packages          = $packageSummaries.ToArray()
    ParseErrors       = $parseErrors.ToArray()
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$jsonPath = Join-Path -Path $resolvedOutput -ChildPath 'audit-report.json'
$mdPath = Join-Path -Path $resolvedOutput -ChildPath 'audit-report.md'

$jsonText = ConvertTo-Json -InputObject $auditReport -Depth 10
[System.IO.File]::WriteAllText($jsonPath, $jsonText + [Environment]::NewLine, $utf8NoBom)

# Render Markdown audit report
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine('# Template & Corpus AST Audit Report')
[void]$md.AppendLine('')
[void]$md.AppendLine("- **Generated (UTC)**: $($auditReport.GeneratedAtUtc)")
[void]$md.AppendLine("- **Reference Template**: ``$refRelPath`` (SHA-256: ``$refSha256``)")
[void]$md.AppendLine("- **Packages Analyzed**: $($packageSummaries.Count)")
[void]$md.AppendLine("- **Package Scripts Parsed**: $totalScriptsParsed (Parse Errors: $($parseErrors.Count))")
[void]$md.AppendLine("- **Template Functions**: $($functionStats.Count) total (**$($activeFunctions.Count) Active**, **$($unusedFunctions.Count) Unused / Dead**)")
[void]$md.AppendLine("- **Template Copies Found**: $($templateDriftList.Count) (**$driftedCount Drifted**)")
[void]$md.AppendLine('')

[void]$md.AppendLine('## 1. Active Template Functions')
[void]$md.AppendLine('')
if ($activeFunctions.Count -gt 0) {
    [void]$md.AppendLine('| Function | Calls | Calling Packages |')
    [void]$md.AppendLine('| :--- | ---: | :--- |')
    foreach ($fn in ($activeFunctions | Sort-Object -Property CallCount -Descending)) {
        [void]$md.AppendLine("| ``$($fn.FunctionName)`` | $($fn.CallCount) | $($fn.CallingPackages -join ', ') |")
    }
}
else {
    [void]$md.AppendLine('_No template functions were called by package scripts._')
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## 2. Unused / Dead Template Functions')
[void]$md.AppendLine('')
if ($unusedFunctions.Count -gt 0) {
    [void]$md.AppendLine('| Function | Calls | Recommendation |')
    [void]$md.AppendLine('| :--- | ---: | :--- |')
    foreach ($fn in ($unusedFunctions | Sort-Object -Property FunctionName)) {
        [void]$md.AppendLine("| ``$($fn.FunctionName)`` | 0 | Exclude from AI Cheat Sheet; candidate for retirement |")
    }
}
else {
    [void]$md.AppendLine('_All defined template functions are actively used._')
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## 3. Template Drift Detection')
[void]$md.AppendLine('')
if ($templateDriftList.Count -gt 0) {
    [void]$md.AppendLine('| Package | Copy Path | Status | SHA-256 (Prefix) |')
    [void]$md.AppendLine('| :--- | :--- | :--- | :--- |')
    foreach ($d in ($templateDriftList | Sort-Object -Property RelativePath)) {
        [void]$md.AppendLine("| $($d.PackageName) | ``$($d.RelativePath)`` | **$($d.DriftStatus)** | ``$($d.Sha256.Substring(0, 12))`` |")
    }
}
else {
    [void]$md.AppendLine('_No local copies of the template were found inside package directories._')
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## 4. Package Automation Readiness Tiers')
[void]$md.AppendLine('')
[void]$md.AppendLine("- **Tier-A-Simple**: $($tierCounts['Tier-A-Simple'])")
[void]$md.AppendLine("- **Tier-B-Moderate**: $($tierCounts['Tier-B-Moderate'])")
[void]$md.AppendLine("- **Tier-C-Complex**: $($tierCounts['Tier-C-Complex'])")
[void]$md.AppendLine('')
if ($packageSummaries.Count -gt 0) {
    [void]$md.AppendLine('| Package | Readiness Tier | Installer Patterns | Template Drift | Reasoning |')
    [void]$md.AppendLine('| :--- | :--- | :--- | :--- | :--- |')
    foreach ($p in $packageSummaries) {
        $patternsStr = if ($p.InstallerPatterns.Count -gt 0) { $p.InstallerPatterns -join ', ' } else { '_None detected_' }
        [void]$md.AppendLine("| $($p.PackageName) | **$($p.ReadinessTier)** | $patternsStr | $($p.TemplateDriftStatus) | $($p.Reasoning) |")
    }
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## 5. Registry Paths Observed')
[void]$md.AppendLine('')
if ($registryOps.Count -gt 0) {
    [void]$md.AppendLine('| Package | File | Line | Operation | Command | Registry Path |')
    [void]$md.AppendLine('| :--- | :--- | ---: | :--- | :--- | :--- |')
    foreach ($r in ($registryOps | Sort-Object -Property RelativePath, LineNumber)) {
        [void]$md.AppendLine("| $($r.PackageName) | ``$($r.RelativePath)`` | $($r.LineNumber) | $($r.Operation) | ``$($r.Command)`` | ``$($r.RegistryPath)`` |")
    }
}
else {
    [void]$md.AppendLine('_No registry operations detected._')
}

if ($parseErrors.Count -gt 0) {
    [void]$md.AppendLine('')
    [void]$md.AppendLine('## 6. Parse Errors')
    [void]$md.AppendLine('')
    [void]$md.AppendLine('| File | Line | Message |')
    [void]$md.AppendLine('| :--- | ---: | :--- |')
    foreach ($pe in ($parseErrors | Sort-Object -Property RelativePath, LineNumber)) {
        $safeMsg = ([string]$pe.Message -replace '\|', '\|' -replace '\r?\n', ' ')
        [void]$md.AppendLine("| ``$($pe.RelativePath)`` | $($pe.LineNumber) | $safeMsg |")
    }
}

[System.IO.File]::WriteAllText($mdPath, $md.ToString(), $utf8NoBom)

[PSCustomObject]@{
    CorpusPath            = $resolvedCorpus
    ReferenceTemplate     = $refRelPath
    TotalFunctionsDefined = $functionStats.Count
    ActiveFunctionCount   = $activeFunctions.Count
    UnusedFunctionCount   = $unusedFunctions.Count
    DriftedTemplateCount  = $driftedCount
    TotalPackagesAnalyzed = $packageSummaries.Count
    AuditReportJson       = $jsonPath
    AuditReportMd         = $mdPath
}
