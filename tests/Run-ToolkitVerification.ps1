<#
.SYNOPSIS
    Self-contained syntax, regression, and Pester v5 verification suite for winpkg-ai.

.DESCRIPTION
    Runs cleanly on Windows PowerShell 5.1 and PowerShell 7+. Verifies:
      0. Zero PowerShell AST parse errors across every .ps1 / .psm1 file in the repository.
      1. 01-extract (Export-PackageCorpus.ps1): binaries excluded and recorded in inventory.csv.
      2. 02-scrub (Invoke-SecretScrub.ps1): synthetic corpus redaction, multi-line PEM private key
         redaction, syntax-safe REDACTED_* tokens (valid PowerShell AST + XML), safe "$env:VAR"
         preservation, ConvertTo-SecureString / mid-line PASSWORD / PIDKEY / Azure Storage / SAS /
         Basic Auth rules, -CustomRulesPath, -InternalDomains, and UTF-8 BOM for .ps1 files.
      3. 03-analyze (Invoke-TemplateAstAudit.ps1): exact template function counts, call counts,
         template drift detection, registry paths, readiness tiers, and ParseErrors Markdown table.
      4. 04-test (Invoke-SandboxTest.ps1 -GenerateOnly): valid .wsb XML, offline Pester v5 staging,
         intermediate sandbox-results.json writes, PostUninstall Pester invocation, separate STDERR
         capture in Invoke-DetectionCheck, non-admin Tier 2 user runner, and fast-fail task polling.
      5. 05-stage (New-MecmDetectionScript.ps1 & New-PackageCatalog.ps1): valid AST, 4-part + Win32
         comma version math, RegistryView::Registry64/Registry32 usage, -PackageRevision,
         -UninstallDisplayNamePattern, and CATALOG.md generation against examples/org-monorepo-blueprint.
      6. Real Pester v5 execution of scripts/04-test/pester/Package.Contract.Tests.ps1 (both
         PostInstall and PostUninstall phases) proving contract tests execute and pass instead of
         skipping during Pester v5 Discovery.
      7. Optional PSScriptAnalyzer check across scripts/ and tests/ using .PSScriptAnalyzerSettings.psd1
         (runs automatically when PSScriptAnalyzer is installed locally).

.PARAMETER KeepTemp
    When specified, preserves the temporary verification directory after completion for inspection.

.PARAMETER RequirePester
    When specified, fails the verification run if Pester v5 is not installed locally.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\tests\Run-ToolkitVerification.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\tests\Run-ToolkitVerification.ps1 -RequirePester
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'CLI verification runner intentionally emits colorized status output to the console.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$KeepTemp,

    [Parameter(Mandatory = $false)]
    [switch]$RequirePester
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

$runId = [guid]::NewGuid().ToString('N').Substring(0, 8)
$tempRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("winpkg-ai-verify-$runId")
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

$tempRegKeysToClean = New-Object System.Collections.Generic.List[string]
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$shellExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }

Write-Host '=== winpkg-ai Toolkit Verification ===' -ForegroundColor Cyan
Write-Host "PowerShell Version : $($PSVersionTable.PSVersion)"
Write-Host "Repository Root    : $repoRoot"
Write-Host "Temp Workspace     : $tempRoot"
Write-Host ''

try {
    # -------------------------------------------------------------------------
    # 0. Repository-wide PowerShell AST syntax validation
    # -------------------------------------------------------------------------
    Write-Host '--- Stage 0: Repository AST Syntax Check ---' -ForegroundColor Cyan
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
    # 1. Stage 1: Export-PackageCorpus.ps1
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 1: Export-PackageCorpus.ps1 ---" -ForegroundColor Cyan
    $extractOut = Join-Path -Path $tempRoot -ChildPath '01-extracted'
    $extractScript = Join-Path -Path $repoRoot -ChildPath 'scripts\01-extract\Export-PackageCorpus.ps1'
    $null = & $extractScript -SourcePath $syntheticCorpus -OutputPath $extractOut

    $copiedBinaries = @(Get-ChildItem -LiteralPath $extractOut -Recurse -File | Where-Object {
        $_.Extension -in @('.msi', '.mst', '.exe', '.cab', '.zip', '.wim')
    })
    Assert-Condition -Name 'Binaries excluded from extracted corpus directory' `
        -Condition ($copiedBinaries.Count -eq 0) `
        -FailureDetail ('Found unexpected binaries: ' + (($copiedBinaries | ForEach-Object { $_.Name }) -join ', '))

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
    # 2. Stage 2: Invoke-SecretScrub.ps1 (Synthetic Corpus + v0.1.1 Hardening)
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 2: Invoke-SecretScrub.ps1 ---" -ForegroundColor Cyan
    $scrubOut = Join-Path -Path $tempRoot -ChildPath '02-scrubbed'
    $scrubScript = Join-Path -Path $repoRoot -ChildPath 'scripts\02-scrub\Invoke-SecretScrub.ps1'
    $null = & $scrubScript -InputPath $extractOut -OutputPath $scrubOut -RedactInternalHosts

    $redactionJsonPath = Join-Path -Path $scrubOut -ChildPath 'redaction-report.json'
    $redactionMdPath = Join-Path -Path $scrubOut -ChildPath 'redaction-report.md'
    Assert-Condition -Name 'redaction-report.json and redaction-report.md generated' `
        -Condition ((Test-Path -LiteralPath $redactionJsonPath) -and (Test-Path -LiteralPath $redactionMdPath))

    $redactionReport = Get-Content -LiteralPath $redactionJsonPath -Raw | ConvertFrom-Json
    Assert-Condition -Name 'Redaction report recorded multiple redactions' `
        -Condition ([int]$redactionReport.Summary.TotalRedactions -ge 8) `
        -FailureDetail "TotalRedactions was $($redactionReport.Summary.TotalRedactions)"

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
    $angleBracketPlaceholders = New-Object System.Collections.Generic.List[string]
    foreach ($sf in $allScrubbedFiles) {
        $txt = [System.IO.File]::ReadAllText($sf.FullName)
        foreach ($secret in $forbiddenSecrets) {
            if ($txt.IndexOf($secret, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $leakedItems.Add("$($sf.Name) leaked '$secret'")
            }
        }
        if ($txt.IndexOf('<REDACTED:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            $angleBracketPlaceholders.Add($sf.Name)
        }
    }
    Assert-Condition -Name 'All fake secrets & internal hosts redacted and never leaked into reports' `
        -Condition ($leakedItems.Count -eq 0) `
        -FailureDetail ($leakedItems -join '; ')

    Assert-Condition -Name 'Scrubbed files use syntax-safe REDACTED_* tokens (zero <REDACTED:...> angle brackets)' `
        -Condition ($angleBracketPlaceholders.Count -eq 0) `
        -FailureDetail ('Found angle-bracket placeholders in: ' + ($angleBracketPlaceholders -join ', '))

    $scrubbedMsiPath = Join-Path -Path $scrubOut -ChildPath 'packages\SampleApp-MSI\Deploy-SampleAppMSI.ps1'
    $scrubbedMsiScript = [System.IO.File]::ReadAllText($scrubbedMsiPath)
    Assert-Condition -Name 'Legitimate MSI ProductCode GUID preserved intact during secret scrubbing' `
        -Condition ($scrubbedMsiScript.Contains('{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}'))

    $msiBytes = [System.IO.File]::ReadAllBytes($scrubbedMsiPath)
    Assert-Condition -Name 'Scrubbed .ps1 files are written with UTF-8 BOM for Windows PowerShell 5.1 compatibility' `
        -Condition ($msiBytes.Length -ge 3 -and $msiBytes[0] -eq 0xEF -and $msiBytes[1] -eq 0xBB -and $msiBytes[2] -eq 0xBF)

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

    # v0.1.1 Security Hardening Fixture: PEM multi-line, XML validity, safe env vars, new rules, custom rules & internal domains
    $hardeningIn = Join-Path -Path $tempRoot -ChildPath '02-hardening-in'
    $hardeningOut = Join-Path -Path $tempRoot -ChildPath '02-hardening-out'
    New-Item -ItemType Directory -Path $hardeningIn -Force | Out-Null

    $pemFixturePs1 = @'
$SafeEnvPass = "$env:SVC_PASS"
$SafeVarPass = "$Password"
$SafeSecureEnv = ConvertTo-SecureString "$env:SVC_PASS" -AsPlainText -Force
$HardcodedSecure = ConvertTo-SecureString 'PlainTextSecret!99' -AsPlainText -Force
$MsiArgs = "ALLUSERS=1 PASSWORD=InlineMsiPass99 PIDKEY=CUSTOMPID987654 /qn"
$ScCmd = 'sc.exe config SampleSvc obj= ".\svc" password= ScInlinePass88'
$StorageConn = 'DefaultEndpointsProtocol=https;AccountName=demo;AccountKey=ZmFrZUF6dXJlU3RvcmFnZUtleVZhbHVlMTIzNDU2Nzg5MA==;EndpointSuffix=core.windows.net'
$SasUrl = 'https://demo.blob.core.windows.net/pkg/app.zip?sv=2024-01-01&sig=FakeSasSigToken9876543210abcdef%3D'
$BasicHeader = 'Authorization: Basic dXNlcjpzdXBlcnNlY3JldA=='
$CustomToken = 'ACME-TOK-99887766'
$InternalApi = 'https://pkgapi.acme-internal.example/v1/status'
$PrivateKeyPem = @"
-----BEGIN RSA PRIVATE KEY-----
MIIEpAIBAAKCAQEA1111222233334444555566667777888899990000
YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXoxMjM0NTY3ODkwQUJDREVGRw==
QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5
-----END RSA PRIVATE KEY-----
"@
'@
    [System.IO.File]::WriteAllText((Join-Path -Path $hardeningIn -ChildPath 'Hardening-Sample.ps1'), $pemFixturePs1, $utf8NoBom)

    $xmlFixture = @'
<?xml version="1.0" encoding="utf-8"?>
<Configuration>
  <Credentials ApiKey="XmlAttrSecret77!">
    <Password>XmlBodySecret66!</Password>
    <PrivateKey>
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIFakeEcPrivateKeyBodyLine1234567890abcdef
oAoGCCqGSM49AwEHoUQDQgAEFakeEcKeyBodyLineTwo9876543210
-----END EC PRIVATE KEY-----
    </PrivateKey>
  </Credentials>
</Configuration>
'@
    [System.IO.File]::WriteAllText((Join-Path -Path $hardeningIn -ChildPath 'AppConfig.xml'), $xmlFixture, $utf8NoBom)

    $customRulesFile = Join-Path -Path $tempRoot -ChildPath 'custom-rules.json'
    $customRulesJson = @'
[
  {
    "Name": "ACME_CUSTOM_TOKEN",
    "Pattern": "\\bACME-TOK-[0-9]{6,}\\b",
    "Replacement": "REDACTED_ACME_CUSTOM_TOKEN",
    "Placeholder": "REDACTED_ACME_CUSTOM_TOKEN"
  }
]
'@
    [System.IO.File]::WriteAllText($customRulesFile, $customRulesJson, $utf8NoBom)

    $null = & $scrubScript `
        -InputPath $hardeningIn `
        -OutputPath $hardeningOut `
        -RedactInternalHosts `
        -InternalDomains @('acme-internal.example') `
        -CustomRulesPath $customRulesFile

    $scrubbedHardPs1Path = Join-Path -Path $hardeningOut -ChildPath 'Hardening-Sample.ps1'
    $scrubbedHardPs1 = [System.IO.File]::ReadAllText($scrubbedHardPs1Path)
    $scrubbedHardXmlPath = Join-Path -Path $hardeningOut -ChildPath 'AppConfig.xml'
    $scrubbedHardXml = [System.IO.File]::ReadAllText($scrubbedHardXmlPath)
    $hardReportJson = [System.IO.File]::ReadAllText((Join-Path -Path $hardeningOut -ChildPath 'redaction-report.json'))
    $hardReportMd = [System.IO.File]::ReadAllText((Join-Path -Path $hardeningOut -ChildPath 'redaction-report.md'))

    $hardeningLeaks = New-Object System.Collections.Generic.List[string]
    $hardeningSecrets = @(
        'MIIEpAIBAAKCAQEA1111222233334444555566667777888899990000',
        'YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXoxMjM0NTY3ODkwQUJDREVGRw==',
        'QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5',
        'MHcCAQEEIFakeEcPrivateKeyBodyLine1234567890abcdef',
        'oAoGCCqGSM49AwEHoUQDQgAEFakeEcKeyBodyLineTwo9876543210',
        'PlainTextSecret!99',
        'InlineMsiPass99',
        'CUSTOMPID987654',
        'ScInlinePass88',
        'ZmFrZUF6dXJlU3RvcmFnZUtleVZhbHVlMTIzNDU2Nzg5MA==',
        'FakeSasSigToken9876543210abcdef',
        'dXNlcjpzdXBlcnNlY3JldA==',
        'XmlAttrSecret77!',
        'XmlBodySecret66!',
        'ACME-TOK-99887766',
        'pkgapi.acme-internal.example'
    )
    foreach ($sec in $hardeningSecrets) {
        foreach ($blobName in @('Hardening-Sample.ps1', 'AppConfig.xml', 'redaction-report.json', 'redaction-report.md')) {
            $blob = switch ($blobName) {
                'Hardening-Sample.ps1'  { $scrubbedHardPs1 }
                'AppConfig.xml'         { $scrubbedHardXml }
                'redaction-report.json' { $hardReportJson }
                'redaction-report.md'   { $hardReportMd }
            }
            if ($blob.IndexOf($sec, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $hardeningLeaks.Add("$blobName leaked '$sec'")
            }
        }
    }
    Assert-Condition -Name 'Multi-line PEM bodies, ConvertTo-SecureString, mid-line switches, Azure/SAS/Basic, custom rules & internal domains all redacted with zero report leakage' `
        -Condition ($hardeningLeaks.Count -eq 0 -and $scrubbedHardPs1.Contains('REDACTED_PRIVATE_KEY') -and $scrubbedHardPs1.Contains('REDACTED_ACME_CUSTOM_TOKEN')) `
        -FailureDetail ($hardeningLeaks -join '; ')

    Assert-Condition -Name 'Safe variable references ("$env:SVC_PASS", "$Password") are NOT falsely redacted' `
        -Condition (
            $scrubbedHardPs1.Contains('$SafeEnvPass = "$env:SVC_PASS"') -and
            $scrubbedHardPs1.Contains('$SafeVarPass = "$Password"') -and
            $scrubbedHardPs1.Contains('ConvertTo-SecureString "$env:SVC_PASS" -AsPlainText -Force')
        ) `
        -FailureDetail 'One or more safe variable references were unexpectedly modified'

    $ht = $null; $he = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($scrubbedHardPs1Path, [ref]$ht, [ref]$he)
    $xmlValid = $false
    try {
        [void]([xml]$scrubbedHardXml)
        $xmlValid = $true
    }
    catch {
        $xmlValid = $false
    }
    Assert-Condition -Name 'Scrubbed PowerShell (Parser::ParseFile) and XML ([xml]) remain syntactically valid with REDACTED_* tokens' `
        -Condition (($null -eq $he -or $he.Count -eq 0) -and $xmlValid) `
        -FailureDetail "PsErrors=$(if ($he) { $he.Count } else { 0 }), XmlValid=$xmlValid"

    # -------------------------------------------------------------------------
    # 3. Stage 3: Invoke-TemplateAstAudit.ps1
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 3: Invoke-TemplateAstAudit.ps1 ---" -ForegroundColor Cyan
    $auditOut = Join-Path -Path $tempRoot -ChildPath '03-audit'
    $auditScript = Join-Path -Path $repoRoot -ChildPath 'scripts\03-analyze\Invoke-TemplateAstAudit.ps1'
    $null = & $auditScript -CorpusPath $scrubOut -TemplateFileName 'LegacyTemplate.ps1' -OutputPath $auditOut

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
        -FailureDetail ('Counts: ' + (($activeMap.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" } | Sort-Object) -join ', '))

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
        -FailureDetail ('Found paths: ' + ($regPaths -join ', '))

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
        -FailureDetail "Tiers: MSI=$($pkgTierMap['SampleApp-MSI']), EXE=$($pkgTierMap['SampleApp-EXE']), Config=$($pkgTierMap['SampleApp-Config'])"

    # Verify ParseErrors Markdown table renders when parse errors exist
    $brokenCorpus = Join-Path -Path $tempRoot -ChildPath '03-broken-corpus'
    $brokenAuditOut = Join-Path -Path $tempRoot -ChildPath '03-broken-audit'
    New-Item -ItemType Directory -Path (Join-Path -Path $brokenCorpus -ChildPath 'packages\BrokenApp') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path -Path $brokenCorpus -ChildPath 'LegacyTemplate.ps1'), "function Write-PkgLog { param([string]`$Message) }`n", $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path -Path $brokenCorpus -ChildPath 'packages\BrokenApp\Deploy-Broken.ps1'), "if (`$true) { Write-PkgLog 'unterminated'`n", $utf8NoBom)
    $null = & $auditScript -CorpusPath $brokenCorpus -TemplateFileName 'LegacyTemplate.ps1' -OutputPath $brokenAuditOut
    $brokenMd = [System.IO.File]::ReadAllText((Join-Path -Path $brokenAuditOut -ChildPath 'audit-report.md'))
    Assert-Condition -Name 'audit-report.md renders ParseErrors table when syntax errors are present' `
        -Condition ($brokenMd.Contains('## 6. Parse Errors') -and $brokenMd.Contains('Deploy-Broken.ps1'))

    # -------------------------------------------------------------------------
    # 4. Stage 4: Invoke-SandboxTest.ps1 -GenerateOnly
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

    # Create a lightweight mock Pester module directory to prove -PesterModulePath offline staging works even on clean hosts
    $mockPesterModDir = Join-Path -Path $tempRoot -ChildPath 'mock-pester-mod'
    New-Item -ItemType Directory -Path $mockPesterModDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path -Path $mockPesterModDir -ChildPath 'Pester.psd1'), "@{ ModuleVersion = '5.7.1' }`n", $utf8NoBom)

    $sbxResult = & $sandboxScript `
        -PackagePath $pkgMsiPath `
        -OutputPath $sandboxOut `
        -DetectionScript $detectMsiOut `
        -PesterModulePath $mockPesterModDir `
        -GenerateOnly

    $wsbXml = [xml]([System.IO.File]::ReadAllText($sbxResult.WsbPath))
    $mappedCount = @($wsbXml.Configuration.MappedFolders.MappedFolder).Count
    $logonCmd = [string]$wsbXml.Configuration.LogonCommand.Command
    Assert-Condition -Name 'Generated .wsb is valid XML with 3 mapped folders and logon command' `
        -Condition ($mappedCount -eq 3 -and $logonCmd -match 'bootstrap-sandbox\.ps1') `
        -FailureDetail "MappedFolders=$mappedCount, LogonCommand='$logonCmd'"

    $stagedPesterManifest = Join-Path -Path (Split-Path -Path $sbxResult.BootstrapPath -Parent) -ChildPath 'Modules\Pester\Pester.psd1'
    Assert-Condition -Name 'Invoke-SandboxTest stages Pester v5 module offline into C:\Harness\Modules\Pester' `
        -Condition ($sbxResult.HasBundledPester -and (Test-Path -LiteralPath $stagedPesterManifest -PathType Leaf))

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

    # Verify key v0.1.1 sandbox harness behaviors in generated bootstrap-sandbox.ps1
    $idxWriteResultsBeforeStep3 = $bootstrapText.IndexOf('Write-SandboxResults -ResultsObject $results')
    $idxStep3Pester = $bootstrapText.IndexOf('# 3. Tier 1 & Tier 2 Pester Contract Tests')
    $idxDetectFnStart = $bootstrapText.IndexOf('function Invoke-DetectionCheck')
    $idxDetectFnEnd = $bootstrapText.IndexOf('function New-RandomComplexPassword')
    $detectFnBody = if ($idxDetectFnStart -ge 0 -and $idxDetectFnEnd -gt $idxDetectFnStart) {
        $bootstrapText.Substring($idxDetectFnStart, $idxDetectFnEnd - $idxDetectFnStart)
    }
    else { '' }

    Assert-Condition -Name 'Bootstrap writes intermediate sandbox-results.json before Step 3, runs PostUninstall Pester, separates STDERR, stages offline Pester, runs non-admin Tier 2, and checks Get-ScheduledTaskInfo / 1641' `
        -Condition (
            $idxWriteResultsBeforeStep3 -gt 0 -and
            $idxStep3Pester -gt $idxWriteResultsBeforeStep3 -and
            $bootstrapText.Contains("Phase       = 'PostUninstall'") -and
            $detectFnBody.Contains('RedirectStandardOutput') -and
            $detectFnBody.Contains('RedirectStandardError') -and
            (-not $detectFnBody.Contains('2>&1')) -and
            $bootstrapText.Contains('Modules\Pester\Pester.psd1') -and
            $bootstrapText.Contains('PesterUnavailable') -and
            $bootstrapText.Contains('Invoke-Tier2AsStandardUser') -and
            $bootstrapText.Contains('Get-ScheduledTaskInfo') -and
            $bootstrapText.Contains('1641')
        )

    # -------------------------------------------------------------------------
    # 5. Stage 5: New-MecmDetectionScript.ps1 (AST, Registry64, Version Math, PackageRevision, Pattern)
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 5: New-MecmDetectionScript.ps1 ---" -ForegroundColor Cyan
    $dt = $null; $de = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($detectMsiOut, [ref]$dt, [ref]$de)
    $detectMsiContent = [System.IO.File]::ReadAllText($detectMsiOut)
    Assert-Condition -Name 'Generated native + registry tattoo MECM detection script parses cleanly and uses RegistryView::Registry64 / Registry32' `
        -Condition (
            ($null -eq $de -or $de.Count -eq 0) -and
            $detectMsiContent.Contains('OpenBaseKey') -and
            $detectMsiContent.Contains('RegistryView]::Registry64') -and
            $detectMsiContent.Contains('RegistryView]::Registry32') -and
            $detectMsiContent.Contains('ConvertTo-NormalizedVersion')
        )

    # Verify 4-part and comma-separated Win32 version normalization logic inside generated detection script
    $versionCheckScript = Join-Path -Path $stageOut -ChildPath 'Verify-VersionMath.ps1'
    $fnEndIdx = $detectMsiContent.IndexOf('function Get-RegistryHiveAndSubKey')
    $versionHelperBlock = $detectMsiContent.Substring($detectMsiContent.IndexOf('function ConvertTo-NormalizedVersion'), $fnEndIdx - $detectMsiContent.IndexOf('function ConvertTo-NormalizedVersion'))
    $versionTestBody = $versionHelperBlock + @'
$cases = @(
    @{ Actual = '2.4';        Min = '2.4.0';   Expect = $true },
    @{ Actual = '2.4.0';      Min = '2.4.0.0'; Expect = $true },
    @{ Actual = '2, 4, 0, 0'; Min = '2.4.0';   Expect = $true },
    @{ Actual = '2';          Min = '2.0.0.0'; Expect = $true },
    @{ Actual = '2.3.9';      Min = '2.4.0';   Expect = $false },
    @{ Actual = '2, 3, 9, 9'; Min = '2.4';     Expect = $false }
)
foreach ($c in $cases) {
    $res = Test-VersionAtLeast -Actual $c.Actual -Minimum $c.Min
    if ($res -ne $c.Expect) {
        Write-Error "Mismatch for Actual='$($c.Actual)' vs Min='$($c.Min)': got $res, expected $($c.Expect)"
        exit 1
    }
}
Write-Output 'VERSION_MATH_OK'
exit 0
'@
    [System.IO.File]::WriteAllText($versionCheckScript, $versionTestBody, $utf8NoBom)
    $verMathOut = (& $shellExe -NoProfile -ExecutionPolicy Bypass -File $versionCheckScript) -join [Environment]::NewLine
    Assert-Condition -Name 'Generated MECM detection script normalizes 2.4 >= 2.4.0, 2.4.0 >= 2.4.0.0, and "2, 4, 0, 0"' `
        -Condition ($LASTEXITCODE -eq 0 -and $verMathOut.Trim() -eq 'VERSION_MATH_OK') `
        -FailureDetail "Exit=$LASTEXITCODE, Output='$verMathOut'"

    # Live execution check: positive detection against an existing temp file
    $probeFile = Join-Path -Path $tempRoot -ChildPath 'probe-app.bin'
    [System.IO.File]::WriteAllText($probeFile, 'probe', $utf8NoBom)
    $detectPosPath = Join-Path -Path $stageOut -ChildPath 'Detect-Positive.ps1'
    $null = & $detectScriptGen -AppName 'ProbeApp' -AppVersion '1.0.0' -FilePath $probeFile -OutputPath $detectPosPath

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

    # Live execution check: -RegistryTattooPath + -PackageRevision (positive and negative)
    $tattooTestKey = "HKCU:\Software\WinPkgAI-Verify-$runId"
    $tempRegKeysToClean.Add($tattooTestKey)
    New-Item -Path $tattooTestKey -Force | Out-Null
    Set-ItemProperty -LiteralPath $tattooTestKey -Name 'Version' -Value '2.4'
    Set-ItemProperty -LiteralPath $tattooTestKey -Name 'PackageRevision' -Value '1.2'

    $detectRevPos = Join-Path -Path $stageOut -ChildPath 'Detect-RevPos.ps1'
    $null = & $detectScriptGen -AppName 'TattooApp' -AppVersion '2.4.0' -RegistryTattooPath $tattooTestKey -PackageRevision '1.2' -OutputPath $detectRevPos
    $revPosOut = (& $shellExe -NoProfile -ExecutionPolicy Bypass -File $detectRevPos) -join [Environment]::NewLine
    $revPosExit = $LASTEXITCODE

    $detectRevNeg = Join-Path -Path $stageOut -ChildPath 'Detect-RevNeg.ps1'
    $null = & $detectScriptGen -AppName 'TattooApp' -AppVersion '2.4.0' -RegistryTattooPath $tattooTestKey -PackageRevision '2.0' -OutputPath $detectRevNeg
    $revNegOut = (& $shellExe -NoProfile -ExecutionPolicy Bypass -File $detectRevNeg) -join [Environment]::NewLine
    $revNegExit = $LASTEXITCODE

    Assert-Condition -Name 'Generated MECM detection script enforces -PackageRevision with 4-part version normalization' `
        -Condition (
            $revPosExit -eq 0 -and $revPosOut.Trim() -eq 'Detected: TattooApp 2.4.0' -and
            $revNegExit -eq 0 -and [string]::IsNullOrWhiteSpace($revNegOut)
        ) `
        -FailureDetail "Pos='$revPosOut' ($revPosExit), Neg='$revNegOut' ($revNegExit)"

    # -UninstallDisplayNamePattern generation, AST validation, and live negative execution
    $detectPatPath = Join-Path -Path $stageOut -ChildPath 'Detect-Pattern.ps1'
    $null = & $detectScriptGen -AppName 'PatternApp' -AppVersion '1.0.0' -UninstallDisplayNamePattern 'WinPkgAI-NonExistent-*' -OutputPath $detectPatPath
    $detectPatContent = [System.IO.File]::ReadAllText($detectPatPath)
    $pt = $null; $pe = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($detectPatPath, [ref]$pt, [ref]$pe)
    $patOut = (& $shellExe -NoProfile -ExecutionPolicy Bypass -File $detectPatPath) -join [Environment]::NewLine
    Assert-Condition -Name 'Generated MECM detection script supports -UninstallDisplayNamePattern (-ilike across Registry64/Registry32)' `
        -Condition (
            ($null -eq $pe -or $pe.Count -eq 0) -and
            $detectPatContent.Contains('-ilike $displayNamePattern') -and
            $LASTEXITCODE -eq 0 -and
            [string]::IsNullOrWhiteSpace($patOut)
        )

    # -------------------------------------------------------------------------
    # 5b. Stage 5b: New-PackageCatalog.ps1 against examples/org-monorepo-blueprint
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 5b: New-PackageCatalog.ps1 ---" -ForegroundColor Cyan
    $catalogScript = Join-Path -Path $repoRoot -ChildPath 'scripts\05-stage\New-PackageCatalog.ps1'
    $blueprintRoot = Join-Path -Path $repoRoot -ChildPath 'examples\org-monorepo-blueprint'
    $blueprintPackages = Join-Path -Path $blueprintRoot -ChildPath 'packages'
    $generatedCatalogPath = Join-Path -Path $stageOut -ChildPath 'CATALOG.md'

    $catalogSummary = & $catalogScript -PackagesRoot $blueprintPackages -OutputPath $generatedCatalogPath
    $catalogText = [System.IO.File]::ReadAllText($generatedCatalogPath)

    Assert-Condition -Name 'New-PackageCatalog.ps1 reports accurate blueprint summary counts (3 total, 2 active, 1 deprecated, 3 MECM, 2 Intune)' `
        -Condition (
            $catalogSummary.TotalApps -eq 3 -and
            $catalogSummary.ActiveApps -eq 2 -and
            $catalogSummary.DeprecatedApps -eq 1 -and
            $catalogSummary.MecmCoverage -eq 3 -and
            $catalogSummary.IntuneCoverage -eq 2 -and
            $catalogSummary.DualPlatformApps -eq 2
        ) `
        -FailureDetail "Summary: Total=$($catalogSummary.TotalApps), Active=$($catalogSummary.ActiveApps), Deprecated=$($catalogSummary.DeprecatedApps), MECM=$($catalogSummary.MecmCoverage), Intune=$($catalogSummary.IntuneCoverage)"

    $expectedCatalogRows = @(
        '| [7-Zip](packages/7-zip/7-zip/) | 7-Zip | `24.08` (r1) | MECM, Intune | `Contoso.Packaging@1.4.0` | `@contoso/endpoint-packaging` | Active |',
        '| [Adobe Acrobat Reader](packages/adobe/acrobat-reader/) | Adobe | `24.005.20320` (r2) | MECM, Intune | `Contoso.Packaging@1.4.0` | `@contoso/workplace-apps` | Active |',
        '| [SAP GUI 7.70](packages/sap/sap-gui/) | SAP | `7.70.11` (r3) | MECM | `Contoso.Packaging@1.3.2` | `@contoso/erp-app-owners` | Deprecated |'
    )
    $missingRows = New-Object System.Collections.Generic.List[string]
    foreach ($expectedRow in $expectedCatalogRows) {
        if (-not $catalogText.Contains($expectedRow)) {
            $missingRows.Add($expectedRow)
        }
    }
    Assert-Condition -Name 'Generated CATALOG.md renders all 3 blueprint apps with exact versions/revs, targets, framework pins, owners, statuses, and relative links' `
        -Condition (
            $missingRows.Count -eq 0 -and
            $catalogText.Contains('| **Total Applications** | 3 |') -and
            $catalogText.Contains('| **Active** | 2 |') -and
            $catalogText.Contains('| **Deprecated** | 1 |') -and
            $catalogText.Contains('| **MECM Coverage** | 3 |') -and
            $catalogText.Contains('| **Intune Coverage** | 2 |')
        ) `
        -FailureDetail ('Missing expected rows: ' + ($missingRows -join '; '))

    # Verify passing blueprint root (parent of packages/) produces identical output without doubling packages/
    $generatedFromRootPath = Join-Path -Path $stageOut -ChildPath 'CATALOG-from-root.md'
    $null = & $catalogScript -PackagesRoot $blueprintRoot -OutputPath $generatedFromRootPath
    $catalogFromRootText = [System.IO.File]::ReadAllText($generatedFromRootPath)
    Assert-Condition -Name 'New-PackageCatalog.ps1 resolves repo root containing packages/ identically without doubling relative link prefixes' `
        -Condition (($catalogFromRootText -replace "\r\n", "`n") -eq ($catalogText -replace "\r\n", "`n"))

    # Verify committed blueprint CATALOG.md matches generator output
    $committedCatalogPath = Join-Path -Path $blueprintRoot -ChildPath 'CATALOG.md'
    $committedCatalogText = if (Test-Path -LiteralPath $committedCatalogPath -PathType Leaf) {
        [System.IO.File]::ReadAllText($committedCatalogPath)
    }
    else { '' }
    Assert-Condition -Name 'Committed examples/org-monorepo-blueprint/CATALOG.md is up to date with New-PackageCatalog.ps1' `
        -Condition (($committedCatalogText -replace "\r\n", "`n") -eq ($catalogText -replace "\r\n", "`n"))

    # -------------------------------------------------------------------------
    # 6. Stage 6: Real Pester v5 Execution of Package.Contract.Tests.ps1
    # -------------------------------------------------------------------------
    Write-Host "`n--- Stage 6: Pester v5 Execution (Package.Contract.Tests.ps1) ---" -ForegroundColor Cyan
    $pesterV5 = Get-Module -ListAvailable -Name Pester |
        Where-Object { $_.Version.Major -eq 5 } |
        Sort-Object Version -Descending |
        Select-Object -First 1

    if ($null -eq $pesterV5) {
        if ($RequirePester) {
            Assert-Condition -Name 'Pester v5 is installed for contract test execution (-RequirePester)' `
                -Condition $false `
                -FailureDetail 'No Pester v5 module found. Install via: Install-Module Pester -MinimumVersion 5.0.0 -MaximumVersion 5.99.99 -Scope CurrentUser -Force -SkipPublisherCheck'
        }
        else {
            Write-Host '[SKIP] Pester v5 not installed locally; skipping live Package.Contract.Tests.ps1 run (pass -RequirePester to enforce).' -ForegroundColor Yellow
        }
    }
    else {
        $pesterManifest = Join-Path -Path $pesterV5.ModuleBase -ChildPath 'Pester.psd1'
        Import-Module -Name $pesterManifest -Force

        $pesterWorkDir = Join-Path -Path $tempRoot -ChildPath '06-pester'
        New-Item -ItemType Directory -Path $pesterWorkDir -Force | Out-Null

        # Mock installed executable with real Win32 version resource
        $sourceExe = Join-Path -Path $env:SystemRoot -ChildPath 'System32\cmd.exe'
        $mockAppExe = Join-Path -Path $pesterWorkDir -ChildPath 'mock-app.exe'
        Copy-Item -LiteralPath $sourceExe -Destination $mockAppExe -Force

        # Mock .lnk shortcut pointing to $mockAppExe
        $mockLnk = Join-Path -Path $pesterWorkDir -ChildPath 'MockApp.lnk'
        $wsh = New-Object -ComObject WScript.Shell
        try {
            $sc = $wsh.CreateShortcut($mockLnk)
            $sc.TargetPath = $mockAppExe
            $sc.Save()
        }
        finally {
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($wsh)
        }

        # Mock readable config file
        $mockCfgIni = Join-Path -Path $pesterWorkDir -ChildPath 'settings.ini'
        [System.IO.File]::WriteAllText($mockCfgIni, "[General]`nMode=Test`n", $utf8NoBom)

        # Mock registry tattoo key
        $pesterTattooKey = "HKCU:\Software\WinPkgAI-Pester-$runId"
        $tempRegKeysToClean.Add($pesterTattooKey)
        New-Item -Path $pesterTattooKey -Force | Out-Null
        Set-ItemProperty -LiteralPath $pesterTattooKey -Name 'Version' -Value '2.4.0'
        Set-ItemProperty -LiteralPath $pesterTattooKey -Name 'PackageRevision' -Value '1.0'

        # Generated detection script checking BOTH mock file and mock tattoo
        $pesterDetectScript = Join-Path -Path $pesterWorkDir -ChildPath 'Detect-MockApp.ps1'
        $null = & $detectScriptGen `
            -AppName 'MockApp' `
            -AppVersion '2.4.0' `
            -FilePath $mockAppExe `
            -MinFileVersion '1.0' `
            -RegistryTattooPath $pesterTattooKey `
            -PackageRevision '1.0' `
            -OutputPath $pesterDetectScript

        # Dynamically pick an existing running service on this Windows machine so StartType + Status assertions execute for real
        $probeSvc = Get-Service | Where-Object {
            $_.Status -eq 'Running' -and $_.StartType.ToString() -in @('Automatic', 'Manual')
        } | Select-Object -First 1

        $expectedServices = if ($null -ne $probeSvc) {
            @(@{ Name = $probeSvc.Name; StartType = $probeSvc.StartType.ToString(); Status = 'Running' })
        }
        else { @() }

        $psExePath = (Get-Command -Name 'powershell.exe').Source
        $contractObj = [ordered]@{
            AppName             = 'MockApp'
            ExpectedVersion     = '2.4.0'
            AllowedExitCodes    = @(0, 3010)
            ExpectedFiles       = @(
                [ordered]@{ Path = $mockAppExe; MinVersion = '1.0.0' }
            )
            ExpectedServices    = $expectedServices
            ExpectedShortcuts   = @($mockLnk)
            RegistryTattoo      = [ordered]@{
                Path       = $pesterTattooKey
                Properties = [ordered]@{
                    Version         = '2.4.0'
                    PackageRevision = '1.0'
                }
            }
            DetectionScriptPath = $pesterDetectScript
            SmokeTest           = [ordered]@{
                ExecutablePath           = $psExePath
                Arguments                = '-NoProfile -WindowStyle Hidden -Command "Start-Sleep -Seconds 20"'
                StabilitySeconds         = 1
                CliCheckArguments        = '-NoProfile -Command "Write-Output 2.4.0"'
                ExpectedCliOutputPattern = '2\.4\.0'
                ConfigFilePath           = $mockCfgIni
            }
        }
        $mockContractPath = Join-Path -Path $pesterWorkDir -ChildPath 'test-config.json'
        [System.IO.File]::WriteAllText($mockContractPath, (ConvertTo-Json -InputObject $contractObj -Depth 8) + [Environment]::NewLine, $utf8NoBom)

        $mockResultsObj = [ordered]@{
            Install   = [ordered]@{ ExitCode = 0 }
            Uninstall = [ordered]@{ ExitCode = 0 }
        }
        $mockResultsPath = Join-Path -Path $pesterWorkDir -ChildPath 'sandbox-results.json'
        [System.IO.File]::WriteAllText($mockResultsPath, (ConvertTo-Json -InputObject $mockResultsObj -Depth 5) + [Environment]::NewLine, $utf8NoBom)

        $contractTestScript = Join-Path -Path $repoRoot -ChildPath 'scripts\04-test\pester\Package.Contract.Tests.ps1'

        # Phase 1: PostInstall
        $postInstallContainer = New-PesterContainer -Path $contractTestScript -Data @{
            ConfigPath  = $mockContractPath
            ResultsPath = $mockResultsPath
            Phase       = 'PostInstall'
        }
        $pCfgInstall = New-PesterConfiguration
        $pCfgInstall.Run.Container = $postInstallContainer
        $pCfgInstall.Run.PassThru = $true
        $pCfgInstall.Output.Verbosity = 'Minimal'
        $installRun = Invoke-Pester -Configuration $pCfgInstall

        $expectedMinPostInstallPasses = if ($expectedServices.Count -gt 0) { 10 } else { 9 }
        Assert-Condition -Name "Pester v5 ($($pesterV5.Version)) PostInstall contract tests executed and passed (Passed=$($installRun.PassedCount), Failed=$($installRun.FailedCount))" `
            -Condition ($installRun.PassedCount -ge $expectedMinPostInstallPasses -and $installRun.FailedCount -eq 0) `
            -FailureDetail "Expected >= $expectedMinPostInstallPasses passed and 0 failed; got Passed=$($installRun.PassedCount), Failed=$($installRun.FailedCount), Skipped=$($installRun.SkippedCount)"

        # Simulate uninstall (remove mock file and registry tattoo)
        Remove-Item -LiteralPath $mockAppExe -Force
        Remove-Item -LiteralPath $pesterTattooKey -Recurse -Force

        # Phase 2: PostUninstall
        $postUninstallContainer = New-PesterContainer -Path $contractTestScript -Data @{
            ConfigPath  = $mockContractPath
            ResultsPath = $mockResultsPath
            Phase       = 'PostUninstall'
        }
        $pCfgUninstall = New-PesterConfiguration
        $pCfgUninstall.Run.Container = $postUninstallContainer
        $pCfgUninstall.Run.PassThru = $true
        $pCfgUninstall.Output.Verbosity = 'Minimal'
        $uninstallRun = Invoke-Pester -Configuration $pCfgUninstall

        Assert-Condition -Name "Pester v5 ($($pesterV5.Version)) PostUninstall contract tests executed and passed (Passed=$($uninstallRun.PassedCount), Failed=$($uninstallRun.FailedCount))" `
            -Condition ($uninstallRun.PassedCount -eq 4 -and $uninstallRun.FailedCount -eq 0) `
            -FailureDetail "Expected 4 passed and 0 failed; got Passed=$($uninstallRun.PassedCount), Failed=$($uninstallRun.FailedCount), Skipped=$($uninstallRun.SkippedCount)"
    }

    # -------------------------------------------------------------------------
    # 7. Stage 7: PSScriptAnalyzer Check (when installed locally; runs after Pester v5 to avoid v6 autoload conflict)
    # -------------------------------------------------------------------------
    $psaModule = Get-Module -ListAvailable -Name PSScriptAnalyzer | Sort-Object Version -Descending | Select-Object -First 1
    if ($null -ne $psaModule) {
        Write-Host "`n--- Stage 7: PSScriptAnalyzer ($($psaModule.Version)) ---" -ForegroundColor Cyan
        Import-Module -Name PSScriptAnalyzer -Force
        $psaSettings = Join-Path -Path $repoRoot -ChildPath '.PSScriptAnalyzerSettings.psd1'
        $psaFindings = @()
        foreach ($psaTarget in @('scripts', 'tests')) {
            $targetPath = Join-Path -Path $repoRoot -ChildPath $psaTarget
            $psaFindings += @(Invoke-ScriptAnalyzer -Path $targetPath -Recurse -Settings $psaSettings)
        }
        $psaSummary = ($psaFindings | ForEach-Object { "$($_.ScriptName):$($_.Line) [$($_.Severity)] $($_.RuleName)" }) -join '; '
        Assert-Condition -Name 'PSScriptAnalyzer reports zero errors and zero warnings across scripts/ and tests/' `
            -Condition ($psaFindings.Count -eq 0) `
            -FailureDetail $psaSummary
    }
}
finally {
    foreach ($regKey in $tempRegKeysToClean) {
        if (Test-Path -LiteralPath $regKey) {
            Remove-Item -LiteralPath $regKey -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $KeepTemp -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host '=== Verification Summary ===' -ForegroundColor Cyan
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
