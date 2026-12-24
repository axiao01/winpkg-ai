<#
.SYNOPSIS
    Self-contained syntax and end-to-end verification suite for winpkg-ai.

.DESCRIPTION
    Requires zero external PowerShell modules and runs cleanly on Windows PowerShell 5.1
    and PowerShell 7+. Verifies:
      1. Zero PowerShell AST parse errors across every .ps1 / .psm1 file in the repository.
      2. 01-extract (Export-PackageCorpus.ps1): binaries excluded from copied tree and accurately
         recorded in inventory.csv.
      3. 02-scrub (Invoke-SecretScrub.ps1): fake secrets and internal hosts redacted cleanly,
         zero raw secret leakage in redaction-report.json / .md, MSI ProductCode GUID preserved,
         and all scrubbed .ps1 files still parse with zero AST errors.
      4. 03-analyze (Invoke-TemplateAstAudit.ps1): exact template function counts (14 total,
         5 active, 9 unused/dead), exact call counts, template drift detection (1 identical,
         1 drifted), registry path extraction, installer patterns, and readiness tiers.
      5. 04-test (Invoke-SandboxTest.ps1 -GenerateOnly): valid .wsb XML manifest and clean
         NT AUTHORITY\SYSTEM Scheduled Task bootstrap script (no PsExec dependency).
      6. 05-stage (New-MecmDetectionScript.ps1): valid AST + live execution confirming
         MECM/Intune STDOUT contract on match and silent exit 0 on mismatch.

.PARAMETER KeepTemp
    When specified, preserves the temporary verification directory after completion for inspection.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\tests\Run-ToolkitVerification.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$KeepTemp
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..')).ProviderPath
$syntheticCorpus = Join-Path -Path $repoRoot -ChildPath 'examples\synthetic-corpus'

$passedChecks = 0
$failedChecks = New-Object System.Collections.Generic.List[string]

function Assert-Condition {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $false)][string]$FailureDetail = ''
    )
    if ($Condition) {
        $script:passedChecks++
        Write-Host "[PASS] $Name" -ForegroundColor Green
    }
    else {
        $msg = if ([string]::IsNullOrWhiteSpace($FailureDetail)) { $Name } else { "$Name -- $FailureDetail" }
        $script:failedChecks.Add($msg)
        Write-Host "[FAIL] $msg" -ForegroundColor Red
    }
}

$tempRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("winpkg-ai-verify-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

Write-Host "=== winpkg-ai Toolkit Verification ===" -ForegroundColor Cyan
Write-Host "PowerShell Version : $($PSVersionTable.PSVersion)"
Write-Host "Repository Root    : $repoRoot"
Write-Host "Temp Workspace     : $tempRoot"
Write-Host ""

try {
    # -------------------------------------------------------------------------
    # 1. Repository-wide PowerShell AST syntax validation
    # -------------------------------------------------------------------------
    Write-Host "--- Stage 0: Repository AST Syntax Check ---" -ForegroundColor Cyan
    $repoPsFiles = @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File | Where-Object {
        ($_.Extension -ieq '.ps1' -or $_.Extension -ieq '.psm1') -and
        $_.FullName -notmatch '[\\/]\.git[\\/]'
    })
    $syntaxErrors = New-Object System.Collections.Generic.List[string]
    foreach ($psFile in $repoPsFiles) {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($psFile.FullName, [ref]$tokens, [ref]$errors)
        if ($errors -and $errors.Count -gt 0) {
            foreach ($err in $errors) {
                $syntaxErrors.Add("$($psFile.FullName):$($err.Extent.StartLineNumber) - $($err.Message)")
            }
        }
    }
    Assert-Condition -Name "All $($repoPsFiles.Count) repo .ps1/.psm1 files parse with zero AST errors" `
        -Condition ($syntaxErrors.Count -eq 0) `
        -FailureDetail ($syntaxErrors -join '; ')

    # -------------------------------------------------------------------------
    # 2. Stage 1: Export-PackageCorpus.ps1
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 1: Export-PackageCorpus.ps1 ---" -ForegroundColor Cyan
    $extractOut = Join-Path -Path $tempRoot -ChildPath '01-extracted'
    $extractScript = Join-Path -Path $repoRoot -ChildPath 'scripts\01-extract\Export-PackageCorpus.ps1'
    $extractResult = & $extractScript -SourcePath $syntheticCorpus -OutputPath $extractOut

    $copiedBinaries = @(Get-ChildItem -LiteralPath $extractOut -Recurse -File | Where-Object {
        $_.Extension -in @('.msi', '.mst', '.exe', '.cab', '.zip', '.wim')
    })
    Assert-Condition -Name 'Binaries excluded from extracted corpus directory' `
        -Condition ($copiedBinaries.Count -eq 0) `
        -FailureDetail ("Found unexpected binaries: " + (($copiedBinaries | ForEach-Object { $_.Name }) -join ', '))

    $invPath = Join-Path -Path $extractOut -ChildPath 'inventory.csv'
    Assert-Condition -Name 'inventory.csv created' -Condition (Test-Path -LiteralPath $invPath -PathType Leaf)

    $invRows = @(Import-Csv -LiteralPath $invPath)
    Assert-Condition -Name 'inventory.csv records all 4 synthetic binaries' `
        -Condition ($invRows.Count -eq 4) `
        -FailureDetail "Expected 4 rows, found $($invRows.Count)"

    $msiRow = $invRows | Where-Object { $_.FileName -eq 'setup.msi' } | Select-Object -First 1
    $mstRow = $invRows | Where-Object { $_.FileName -eq 'transform.mst' } | Select-Object -First 1
    $exeRow = $invRows | Where-Object { $_.FileName -eq 'installer.exe' } | Select-Object -First 1
    $helperRow = $invRows | Where-Object { $_.FileName -eq 'helper.exe' } | Select-Object -First 1

    Assert-Condition -Name 'inventory.csv infers MSI / MSI-Transform / EXE types and package names accurately' `
        -Condition (
            $null -ne $msiRow -and $msiRow.InferredInstallerType -eq 'MSI' -and $msiRow.PackageName -eq 'SampleApp-MSI' -and
            $null -ne $mstRow -and $mstRow.InferredInstallerType -eq 'MSI-Transform' -and $mstRow.PackageName -eq 'SampleApp-MSI' -and
            $null -ne $exeRow -and $exeRow.InferredInstallerType -eq 'EXE' -and $exeRow.PackageName -eq 'SampleApp-EXE' -and
            $null -ne $helperRow -and $helperRow.InferredInstallerType -eq 'EXE' -and $helperRow.PackageName -eq 'SampleApp-Config'
        ) `
        -FailureDetail 'One or more binary inventory rows had unexpected metadata'

    # -------------------------------------------------------------------------
    # 3. Stage 2: Invoke-SecretScrub.ps1
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 2: Invoke-SecretScrub.ps1 ---" -ForegroundColor Cyan
    $scrubOut = Join-Path -Path $tempRoot -ChildPath '02-scrubbed'
    $scrubScript = Join-Path -Path $repoRoot -ChildPath 'scripts\02-scrub\Invoke-SecretScrub.ps1'
    $scrubResult = & $scrubScript -InputPath $extractOut -OutputPath $scrubOut -RedactInternalHosts

    $redactionJsonPath = Join-Path -Path $scrubOut -ChildPath 'redaction-report.json'
    $redactionMdPath = Join-Path -Path $scrubOut -ChildPath 'redaction-report.md'
    Assert-Condition -Name 'redaction-report.json and redaction-report.md generated' `
        -Condition ((Test-Path -LiteralPath $redactionJsonPath) -and (Test-Path -LiteralPath $redactionMdPath))

    $redactionReport = Get-Content -LiteralPath $redactionJsonPath -Raw | ConvertFrom-Json
    Assert-Condition -Name 'Redaction report recorded multiple redactions' `
        -Condition ([int]$redactionReport.Summary.TotalRedactions -ge 8) `
        -FailureDetail "TotalRedactions was $($redactionReport.Summary.TotalRedactions)"

    # Verify NO fake secrets survive in ANY scrubbed file OR in redaction reports
    $forbiddenSecrets = @(
        'FAKE-1234-5678-9012',
        'DummyPass123!',
        'fake_token_9876543210abcdef',
        'FakeDbPass!99',
        'DummyIniPass456!',
        'fileserver01.corp.local',
        '10.24.8.15',
        'appdb01.internal.corp',
        'telemetry01.internal.corp'
    )

    $allScrubbedFiles = @(Get-ChildItem -LiteralPath $scrubOut -Recurse -File)
    $leakedItems = New-Object System.Collections.Generic.List[string]
    foreach ($sf in $allScrubbedFiles) {
        $txt = [System.IO.File]::ReadAllText($sf.FullName)
        foreach ($secret in $forbiddenSecrets) {
            if ($txt.IndexOf($secret, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $leakedItems.Add("$($sf.Name) leaked '$secret'")
            }
        }
    }
    Assert-Condition -Name 'All fake secrets & internal hosts redacted and never leaked into reports' `
        -Condition ($leakedItems.Count -eq 0) `
        -FailureDetail ($leakedItems -join '; ')

    # Verify MSI ProductCode GUID was NOT falsely scrubbed
    $scrubbedMsiScript = [System.IO.File]::ReadAllText((Join-Path -Path $scrubOut -ChildPath 'packages\SampleApp-MSI\Deploy-SampleAppMSI.ps1'))
    Assert-Condition -Name 'Legitimate MSI ProductCode GUID preserved intact during secret scrubbing' `
        -Condition ($scrubbedMsiScript.Contains('{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}'))

    # Verify all scrubbed .ps1 files still parse cleanly with zero AST errors
    $scrubbedPsFiles = @(Get-ChildItem -LiteralPath $scrubOut -Recurse -File -Filter '*.ps1')
    $scrubSyntaxErrors = New-Object System.Collections.Generic.List[string]
    foreach ($psf in $scrubbedPsFiles) {
        $t = $null; $e = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($psf.FullName, [ref]$t, [ref]$e)
        if ($e -and $e.Count -gt 0) {
            $scrubSyntaxErrors.Add("$($psf.Name): $($e[0].Message)")
        }
    }
    Assert-Condition -Name 'All scrubbed .ps1 files retain valid PowerShell AST syntax' `
        -Condition ($scrubSyntaxErrors.Count -eq 0) `
        -FailureDetail ($scrubSyntaxErrors -join '; ')

    # -------------------------------------------------------------------------
    # 4. Stage 3: Invoke-TemplateAstAudit.ps1
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 3: Invoke-TemplateAstAudit.ps1 ---" -ForegroundColor Cyan
    $auditOut = Join-Path -Path $tempRoot -ChildPath '03-audit'
    $auditScript = Join-Path -Path $repoRoot -ChildPath 'scripts\03-analyze\Invoke-TemplateAstAudit.ps1'
    $auditSummary = & $auditScript -CorpusPath $scrubOut -TemplateFileName 'LegacyTemplate.ps1' -OutputPath $auditOut

    $auditJsonPath = Join-Path -Path $auditOut -ChildPath 'audit-report.json'
    $auditMdPath = Join-Path -Path $auditOut -ChildPath 'audit-report.md'
    Assert-Condition -Name 'audit-report.json and audit-report.md generated' `
        -Condition ((Test-Path -LiteralPath $auditJsonPath) -and (Test-Path -LiteralPath $auditMdPath))

    $audit = Get-Content -LiteralPath $auditJsonPath -Raw | ConvertFrom-Json

    Assert-Condition -Name 'AST audit discovers 14 template functions (5 Active, 9 Unused/Dead)' `
        -Condition (
            [int]$audit.ReferenceTemplate.TotalFunctionsDefined -eq 14 -and
            [int]$audit.Summary.ActiveFunctionCount -eq 5 -and
            [int]$audit.Summary.UnusedFunctionCount -eq 9
        ) `
        -FailureDetail "Total=$($audit.ReferenceTemplate.TotalFunctionsDefined), Active=$($audit.Summary.ActiveFunctionCount), Unused=$($audit.Summary.UnusedFunctionCount)"

    $activeMap = @{}
    foreach ($af in @($audit.TemplateFunctions.Active)) {
        $activeMap[$af.FunctionName] = [int]$af.CallCount
    }
    Assert-Condition -Name 'Exact active function call counts match synthetic corpus' `
        -Condition (
            $activeMap['Write-PkgLog'] -eq 6 -and
            $activeMap['Invoke-MsiInstall'] -eq 2 -and
            $activeMap['Invoke-ExeInstall'] -eq 3 -and
            $activeMap['Set-AppRegistryTattoo'] -eq 3 -and
            $activeMap['Remove-AppRegistryTattoo'] -eq 3
        ) `
        -FailureDetail ("Counts: " + ($activeMap.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" } | Sort-Object) -join ', ')

    $driftMsi = @($audit.TemplateDrift) | Where-Object { $_.PackageName -eq 'SampleApp-MSI' } | Select-Object -First 1
    $driftCfg = @($audit.TemplateDrift) | Where-Object { $_.PackageName -eq 'SampleApp-Config' } | Select-Object -First 1
    Assert-Condition -Name 'Template drift detection identifies 1 Identical copy and 1 Drifted copy' `
        -Condition (
            [int]$audit.Summary.TemplateCopiesFound -eq 2 -and
            [int]$audit.Summary.DriftedTemplateCount -eq 1 -and
            $null -ne $driftMsi -and $driftMsi.DriftStatus -eq 'Identical' -and
            $null -ne $driftCfg -and $driftCfg.DriftStatus -eq 'Drifted'
        ) `
        -FailureDetail "Copies=$($audit.Summary.TemplateCopiesFound), Drifted=$($audit.Summary.DriftedTemplateCount)"

    $regPaths = @($audit.RegistryOperations | ForEach-Object { $_.RegistryPath } | Select-Object -Unique)
    Assert-Condition -Name 'Registry paths extracted across HKLM and HKCU' `
        -Condition (
            ($regPaths -contains 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp-MSI') -and
            ($regPaths -contains 'HKLM:\SOFTWARE\Contoso\SampleApp-EXE') -and
            ($regPaths -contains 'HKCU:\Software\Contoso\SampleAppConfig')
        ) `
        -FailureDetail ("Found paths: " + ($regPaths -join ', '))

    $pkgTierMap = @{}
    foreach ($p in @($audit.Packages)) {
        $pkgTierMap[$p.PackageName] = $p.ReadinessTier
    }
    Assert-Condition -Name 'Heuristic automation readiness tiers stratify packages into Tier-A, Tier-B, and Tier-C' `
        -Condition (
            $pkgTierMap['SampleApp-MSI'] -eq 'Tier-A-Simple' -and
            $pkgTierMap['SampleApp-EXE'] -eq 'Tier-B-Moderate' -and
            $pkgTierMap['SampleApp-Config'] -eq 'Tier-C-Complex'
        ) `
        -FailureDetail ("Tiers: MSI=$($pkgTierMap['SampleApp-MSI']), EXE=$($pkgTierMap['SampleApp-EXE']), Config=$($pkgTierMap['SampleApp-Config'])")

    # -------------------------------------------------------------------------
    # 5. Stage 4: Invoke-SandboxTest.ps1 -GenerateOnly
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 4: Invoke-SandboxTest.ps1 (-GenerateOnly) ---" -ForegroundColor Cyan
    $sandboxOut = Join-Path -Path $tempRoot -ChildPath '04-sandbox'
    $sandboxScript = Join-Path -Path $repoRoot -ChildPath 'scripts\04-test\Invoke-SandboxTest.ps1'
    $pkgMsiPath = Join-Path -Path $syntheticCorpus -ChildPath 'packages\SampleApp-MSI'

    $stageOut = Join-Path -Path $tempRoot -ChildPath '05-stage'
    New-Item -ItemType Directory -Path $stageOut -Force | Out-Null
    $detectScriptGen = Join-Path -Path $repoRoot -ChildPath 'scripts\05-stage\New-MecmDetectionScript.ps1'
    $detectMsiOut = Join-Path -Path $stageOut -ChildPath 'Detect-SampleAppMSI.ps1'

    $null = & $detectScriptGen `
        -AppName 'SampleApp-MSI' `
        -AppVersion '2.4.0' `
        -ProductCode '{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}' `
        -RegistryTattooPath 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp-MSI' `
        -OutputPath $detectMsiOut

    $sbxResult = & $sandboxScript `
        -PackagePath $pkgMsiPath `
        -OutputPath $sandboxOut `
        -DetectionScript $detectMsiOut `
        -GenerateOnly

    $wsbXml = [xml]([System.IO.File]::ReadAllText($sbxResult.WsbPath))
    $mappedCount = @($wsbXml.Configuration.MappedFolders.MappedFolder).Count
    $logonCmd = [string]$wsbXml.Configuration.LogonCommand.Command
    Assert-Condition -Name 'Generated .wsb is valid XML with 3 mapped folders and logon command' `
        -Condition ($mappedCount -eq 3 -and $logonCmd -match 'bootstrap-sandbox\.ps1') `
        -FailureDetail "MappedFolders=$mappedCount, LogonCommand='$logonCmd'"

    $bootstrapText = [System.IO.File]::ReadAllText($sbxResult.BootstrapPath)
    $bt = $null; $be = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($sbxResult.BootstrapPath, [ref]$bt, [ref]$be)
    Assert-Condition -Name 'Generated bootstrap-sandbox.ps1 parses cleanly and runs as NT AUTHORITY\SYSTEM via Scheduled Task (no PsExec)' `
        -Condition (
            ($null -eq $be -or $be.Count -eq 0) -and
            $bootstrapText.Contains('NT AUTHORITY\SYSTEM') -and
            $bootstrapText.Contains('Register-ScheduledTask') -and
            ($bootstrapText.IndexOf('psexec', [System.StringComparison]::OrdinalIgnoreCase) -lt 0)
        )

    # -------------------------------------------------------------------------
    # 6. Stage 5: New-MecmDetectionScript.ps1 (AST + Live Execution Contract)
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 5: New-MecmDetectionScript.ps1 ---" -ForegroundColor Cyan
    $dt = $null; $de = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($detectMsiOut, [ref]$dt, [ref]$de)
    Assert-Condition -Name 'Generated native + registry tattoo MECM detection script parses with zero AST errors' `
        -Condition ($null -eq $de -or $de.Count -eq 0)

    # Live execution check: positive detection against an existing temp file
    $probeFile = Join-Path -Path $tempRoot -ChildPath 'probe-app.bin'
    [System.IO.File]::WriteAllText($probeFile, 'probe', (New-Object System.Text.UTF8Encoding($false)))
    $detectPosPath = Join-Path -Path $stageOut -ChildPath 'Detect-Positive.ps1'
    $null = & $detectScriptGen -AppName 'ProbeApp' -AppVersion '1.0.0' -FilePath $probeFile -OutputPath $detectPosPath

    $shellExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $posStdout = (& $shellExe -NoProfile -ExecutionPolicy Bypass -File $detectPosPath) -join [Environment]::NewLine
    $posExit = $LASTEXITCODE
    Assert-Condition -Name 'Generated MECM detection script emits STDOUT and exit 0 when detected' `
        -Condition ($posExit -eq 0 -and $posStdout.Trim() -eq 'Detected: ProbeApp 1.0.0') `
        -FailureDetail "Exit=$posExit, Stdout='$posStdout'"

    # Live execution check: negative detection against a missing file (empty STDOUT + exit 0)
    $missingFile = Join-Path -Path $tempRoot -ChildPath 'does-not-exist.exe'
    $detectNegPath = Join-Path -Path $stageOut -ChildPath 'Detect-Negative.ps1'
    $null = & $detectScriptGen -AppName 'ProbeApp' -AppVersion '1.0.0' -FilePath $missingFile -OutputPath $detectNegPath

    $negStdout = (& $shellExe -NoProfile -ExecutionPolicy Bypass -File $detectNegPath) -join [Environment]::NewLine
    $negExit = $LASTEXITCODE
    Assert-Condition -Name 'Generated MECM detection script emits empty STDOUT and exit 0 when NOT detected' `
        -Condition ($negExit -eq 0 -and [string]::IsNullOrWhiteSpace($negStdout)) `
        -FailureDetail "Exit=$negExit, Stdout='$negStdout'"
}
finally {
    if (-not $KeepTemp -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ""
Write-Host "=== Verification Summary ===" -ForegroundColor Cyan
Write-Host "Passed : $passedChecks"
Write-Host "Failed : $($failedChecks.Count)"

if ($failedChecks.Count -gt 0) {
    Write-Host "`nFailures:" -ForegroundColor Red
    foreach ($f in $failedChecks) {
        Write-Host " - $f" -ForegroundColor Red
    }
    exit 1
}

Write-Host "`nAll winpkg-ai verification checks passed!" -ForegroundColor Green
exit 0
