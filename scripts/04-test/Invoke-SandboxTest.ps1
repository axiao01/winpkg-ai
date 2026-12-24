<#
.SYNOPSIS
    Generates and optionally launches an ephemeral Windows Sandbox test run for a package.

.DESCRIPTION
    Builds a self-contained Windows Sandbox (.wsb) manifest and bootstrap script that:
      1. Mounts the target package directory read-only at C:\Package.
      2. Mounts the generated harness and Pester contract test suite read-only at C:\Harness.
      3. Mounts an output directory read-write at C:\TestOutput for logs and structured results.
      4. Executes the package install and uninstall as NT AUTHORITY\SYSTEM via a one-shot
         Windows Scheduled Task (no third-party PsExec download required).
      5. Runs optional MECM detection checks (post-install and post-uninstall) and Pester v5
         Tier 1 / Tier 2 contract tests, writing sandbox-results.json to C:\TestOutput.

    Use -GenerateOnly (alias -DryRun) to generate and validate all artifacts without launching
    WindowsSandbox.exe (ideal for CI or machines without Windows Sandbox enabled).

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER PackagePath
    Path to the local application package folder to mount read-only inside Windows Sandbox.

.PARAMETER OutputPath
    Directory where sandbox-run.wsb, harness files, and test output logs will be created.

.PARAMETER InstallScript
    Relative path (inside PackagePath) to the install script. If omitted, auto-detects
    Deploy-*.ps1 or Install*.ps1 inside PackagePath.

.PARAMETER InstallArguments
    Arguments passed to InstallScript during the SYSTEM install phase.
    Defaults to '-DeploymentType Install'.

.PARAMETER UninstallScript
    Optional relative path (inside PackagePath) to an uninstall script. If omitted, reuses
    InstallScript with -UninstallArguments.

.PARAMETER UninstallArguments
    Arguments passed during the SYSTEM uninstall phase. Defaults to '-DeploymentType Uninstall'.

.PARAMETER DetectionScript
    Optional path to an MECM/Intune PowerShell detection script to copy into the harness and
    evaluate after install (must detect) and after uninstall (must not detect).

.PARAMETER PesterTestPath
    Optional path to a Pester v5 contract test file. Defaults to
    scripts/04-test/pester/Package.Contract.Tests.ps1 next to this script.

.PARAMETER TestConfigPath
    Optional path to a JSON contract configuration file consumed by Package.Contract.Tests.ps1.

.PARAMETER MemoryMB
    Memory allocated to Windows Sandbox in MB (default: 4096).

.PARAMETER EnableNetworking
    Enables networking inside Windows Sandbox. Disabled by default for hermetic testing.

.PARAMETER EnableVGpu
    Enables vGPU inside Windows Sandbox. Disabled by default for deterministic headless runs.

.PARAMETER TimeoutSeconds
    Maximum wait time in seconds when launching Windows Sandbox interactively (default: 900).

.PARAMETER GenerateOnly
    Alias: -DryRun. Generates and validates sandbox-run.wsb and harness scripts without
    launching WindowsSandbox.exe.

.EXAMPLE
    .\Invoke-SandboxTest.ps1 -PackagePath .\examples\synthetic-corpus\packages\SampleApp-MSI -OutputPath .\tmp\04-sandbox -GenerateOnly

.EXAMPLE
    .\Invoke-SandboxTest.ps1 -PackagePath C:\Pkg\MyApp -OutputPath C:\Temp\SandboxOut -DetectionScript C:\Pkg\Detect-MyApp.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$PackagePath,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter(Mandatory = $false)]
    [string]$InstallScript,

    [Parameter(Mandatory = $false)]
    [string]$InstallArguments = '-DeploymentType Install',

    [Parameter(Mandatory = $false)]
    [string]$UninstallScript,

    [Parameter(Mandatory = $false)]
    [string]$UninstallArguments = '-DeploymentType Uninstall',

    [Parameter(Mandatory = $false)]
    [string]$DetectionScript,

    [Parameter(Mandatory = $false)]
    [string]$PesterTestPath,

    [Parameter(Mandatory = $false)]
    [string]$TestConfigPath,

    [Parameter(Mandatory = $false)]
    [ValidateRange(2048, 65536)]
    [int]$MemoryMB = 4096,

    [Parameter(Mandatory = $false)]
    [switch]$EnableNetworking,

    [Parameter(Mandatory = $false)]
    [switch]$EnableVGpu,

    [Parameter(Mandatory = $false)]
    [ValidateRange(60, 7200)]
    [int]$TimeoutSeconds = 900,

    [Parameter(Mandatory = $false)]
    [Alias('DryRun')]
    [switch]$GenerateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$resolvedPackage = (Resolve-Path -LiteralPath $PackagePath).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedPackage -PathType Container)) {
    throw "PackagePath '$PackagePath' is not a directory."
}

# Auto-detect install script if omitted
if ([string]::IsNullOrWhiteSpace($InstallScript)) {
    $candidates = @(Get-ChildItem -LiteralPath $resolvedPackage -File -Filter '*.ps1' | Where-Object {
        $_.Name -match '^(Deploy-|Install)' -and $_.Name -notmatch '^LegacyTemplate\.ps1$'
    } | Sort-Object Name)
    if ($candidates.Count -gt 0) {
        $InstallScript = $candidates[0].Name
    }
    else {
        $InstallScript = 'Deploy-Application.ps1'
    }
}

if ([string]::IsNullOrWhiteSpace($UninstallScript)) {
    $UninstallScript = $InstallScript
}

# Create output folder structure
if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}
$resolvedOutputRoot = (Resolve-Path -LiteralPath $OutputPath).ProviderPath
$harnessDir = Join-Path -Path $resolvedOutputRoot -ChildPath 'harness'
$resultsDir = Join-Path -Path $resolvedOutputRoot -ChildPath 'results'

foreach ($dir in @($harnessDir, $resultsDir)) {
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

# Copy Pester contract suite into harness if available
if ([string]::IsNullOrWhiteSpace($PesterTestPath)) {
    $defaultPesterDir = Join-Path -Path $PSScriptRoot -ChildPath 'pester'
    $defaultPesterFile = Join-Path -Path $defaultPesterDir -ChildPath 'Package.Contract.Tests.ps1'
    if (Test-Path -LiteralPath $defaultPesterFile -PathType Leaf) {
        $PesterTestPath = $defaultPesterFile
    }
}

$hasPesterTests = $false
if (-not [string]::IsNullOrWhiteSpace($PesterTestPath) -and (Test-Path -LiteralPath $PesterTestPath -PathType Leaf)) {
    Copy-Item -LiteralPath $PesterTestPath -Destination (Join-Path -Path $harnessDir -ChildPath 'Package.Contract.Tests.ps1') -Force
    $hasPesterTests = $true
}

$hasTestConfig = $false
if (-not [string]::IsNullOrWhiteSpace($TestConfigPath)) {
    if (-not (Test-Path -LiteralPath $TestConfigPath -PathType Leaf)) {
        throw "TestConfigPath '$TestConfigPath' does not exist."
    }
    Copy-Item -LiteralPath $TestConfigPath -Destination (Join-Path -Path $harnessDir -ChildPath 'test-config.json') -Force
    $hasTestConfig = $true
}

$hasDetectionScript = $false
if (-not [string]::IsNullOrWhiteSpace($DetectionScript)) {
    if (-not (Test-Path -LiteralPath $DetectionScript -PathType Leaf)) {
        throw "DetectionScript '$DetectionScript' does not exist."
    }
    Copy-Item -LiteralPath $DetectionScript -Destination (Join-Path -Path $harnessDir -ChildPath 'Detect-Application.ps1') -Force
    $hasDetectionScript = $true
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Write harness run configuration JSON
$runConfig = [ordered]@{
    InstallScript      = $InstallScript
    InstallArguments   = $InstallArguments
    UninstallScript    = $UninstallScript
    UninstallArguments = $UninstallArguments
    HasDetectionScript = $hasDetectionScript
    HasPesterTests     = $hasPesterTests
    HasTestConfig      = $hasTestConfig
    AllowedExitCodes   = @(0, 3010)
}
$runConfigPath = Join-Path -Path $harnessDir -ChildPath 'run-config.json'
[System.IO.File]::WriteAllText($runConfigPath, (ConvertTo-Json -InputObject $runConfig -Depth 5) + [Environment]::NewLine, $utf8NoBom)

# Generate bootstrap-sandbox.ps1 executed inside Windows Sandbox at logon
$bootstrapContent = @'
<#
.SYNOPSIS
    In-sandbox bootstrap runner for winpkg-ai Tier 1 (SYSTEM) and Tier 2 (Standard User) tests.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$outputRoot = 'C:\TestOutput'
$packageRoot = 'C:\Package'
$harnessRoot = 'C:\Harness'
$transcriptPath = Join-Path -Path $outputRoot -ChildPath 'bootstrap-transcript.log'
Start-Transcript -Path $transcriptPath -Force | Out-Null

function Invoke-AsSystemViaScheduledTask {
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $false)][string]$Arguments,
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$ExitCodeFile,
        [Parameter(Mandatory = $false)][int]$TimeoutSec = 600
    )

    $wrapperPath = Join-Path -Path $env:TEMP -ChildPath ("$TaskName-wrapper.ps1")
    $escapedScript = $ScriptPath.Replace("'", "''")
    $escapedLog = $LogPath.Replace("'", "''")
    $escapedExit = $ExitCodeFile.Replace("'", "''")

    $wrapperBody = @"
`$ErrorActionPreference = 'Continue'
Start-Transcript -Path '$escapedLog' -Force | Out-Null
`$exitCode = 1
try {
    & '$escapedScript' $Arguments
    if (`$null -ne `$LASTEXITCODE) {
        `$exitCode = [int]`$LASTEXITCODE
    }
    elseif (`$?) {
        `$exitCode = 0
    }
}
catch {
    Write-Error `$_.Exception.Message
    `$exitCode = 1
}
finally {
    Set-Content -LiteralPath '$escapedExit' -Value ([string]`$exitCode) -Encoding ASCII
    Stop-Transcript | Out-Null
}
exit `$exitCode
"@
    Set-Content -LiteralPath $wrapperPath -Value $wrapperBody -Encoding UTF8

    if (Test-Path -LiteralPath $ExitCodeFile) {
        Remove-Item -LiteralPath $ExitCodeFile -Force
    }

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$wrapperPath`""
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSec)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Start-ScheduledTask -TaskName $TaskName
        while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
            Start-Sleep -Seconds 2
            $taskState = (Get-ScheduledTask -TaskName $TaskName).State
            if ($taskState -ne 'Running' -and (Test-Path -LiteralPath $ExitCodeFile)) {
                break
            }
        }
    }
    finally {
        $sw.Stop()
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }

    $recordedExit = -1
    if (Test-Path -LiteralPath $ExitCodeFile) {
        $rawCode = (Get-Content -LiteralPath $ExitCodeFile -Raw).Trim()
        [void][int]::TryParse($rawCode, [ref]$recordedExit)
    }

    return [PSCustomObject]@{
        Context         = 'NT AUTHORITY\SYSTEM'
        ExitCode        = $recordedExit
        DurationSeconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        LogFile         = $LogPath
    }
}

function Invoke-DetectionCheck {
    param([Parameter(Mandatory = $true)][string]$DetectPath)
    $stdoutLines = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $DetectPath 2>&1)
    $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    $stdoutText = ($stdoutLines | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Stdout   = $stdoutText.Trim()
        Detected = ($exitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($stdoutText))
    }
}

$results = [ordered]@{
    StartedAtUtc         = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    CompletedAtUtc       = $null
    Install              = $null
    DetectionPostInstall = $null
    PesterTier1And2      = $null
    Uninstall            = $null
    DetectionPostUninstall = $null
    OverallPassed        = $false
}

try {
    $cfg = Get-Content -LiteralPath (Join-Path -Path $harnessRoot -ChildPath 'run-config.json') -Raw | ConvertFrom-Json
    $allowedCodes = @($cfg.AllowedExitCodes)

    # Copy package to local temp folder so installers requiring writable staging behave normally
    $localPkgDir = 'C:\Temp\PackageCopy'
    if (Test-Path -LiteralPath $localPkgDir) { Remove-Item -LiteralPath $localPkgDir -Recurse -Force }
    Copy-Item -LiteralPath $packageRoot -Destination $localPkgDir -Recurse -Force

    # 1. Tier 1 Install as NT AUTHORITY\SYSTEM
    $installScriptFull = Join-Path -Path $localPkgDir -ChildPath $cfg.InstallScript
    $results.Install = Invoke-AsSystemViaScheduledTask `
        -TaskName 'WinPkgAI-Install-SYSTEM' `
        -ScriptPath $installScriptFull `
        -Arguments $cfg.InstallArguments `
        -LogPath (Join-Path -Path $outputRoot -ChildPath 'install-system.log') `
        -ExitCodeFile (Join-Path -Path $outputRoot -ChildPath 'install-exitcode.txt')

    $installOk = $allowedCodes -contains $results.Install.ExitCode

    # 2. Post-Install Detection Check
    $detectPath = Join-Path -Path $harnessRoot -ChildPath 'Detect-Application.ps1'
    $detectInstallOk = $true
    if ($cfg.HasDetectionScript -and (Test-Path -LiteralPath $detectPath)) {
        $results.DetectionPostInstall = Invoke-DetectionCheck -DetectPath $detectPath
        $detectInstallOk = [bool]$results.DetectionPostInstall.Detected
    }

    # 3. Tier 1 & Tier 2 Pester Contract Tests (runs as interactive standard user)
    $pesterOk = $true
    $pesterScript = Join-Path -Path $harnessRoot -ChildPath 'Package.Contract.Tests.ps1'
    if ($cfg.HasPesterTests -and (Test-Path -LiteralPath $pesterScript)) {
        $pesterMod = Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -ge 5 } | Select-Object -First 1
        if ($null -ne $pesterMod) {
            Import-Module Pester -MinimumVersion 5.0.0 -Force
            $pesterConfigPath = Join-Path -Path $harnessRoot -ChildPath 'test-config.json'
            $pesterXmlPath = Join-Path -Path $outputRoot -ChildPath 'pester-results.xml'
            $containerData = @{
                ConfigPath  = if (Test-Path -LiteralPath $pesterConfigPath) { $pesterConfigPath } else { '' }
                ResultsPath = (Join-Path -Path $outputRoot -ChildPath 'sandbox-results.json')
            }
            $container = New-PesterContainer -Path $pesterScript -Data $containerData
            $pCfg = New-PesterConfiguration
            $pCfg.Run.Container = $container
            $pCfg.Run.PassThru = $true
            $pCfg.TestResult.Enabled = $true
            $pCfg.TestResult.OutputPath = $pesterXmlPath
            $pRun = Invoke-Pester -Configuration $pCfg
            $results.PesterTier1And2 = [ordered]@{
                Passed     = $pRun.PassedCount
                Failed     = $pRun.FailedCount
                Skipped    = $pRun.SkippedCount
                ResultsXml = $pesterXmlPath
            }
            $pesterOk = ($pRun.FailedCount -eq 0)
        }
        else {
            $results.PesterTier1And2 = [ordered]@{
                Passed  = 0
                Failed  = 0
                Skipped = 1
                Note    = 'Pester v5 not preinstalled in sandbox image; skipped Pester runner.'
            }
        }
    }

    # 4. Tier 1 Uninstall as NT AUTHORITY\SYSTEM
    $uninstallScriptFull = Join-Path -Path $localPkgDir -ChildPath $cfg.UninstallScript
    $results.Uninstall = Invoke-AsSystemViaScheduledTask `
        -TaskName 'WinPkgAI-Uninstall-SYSTEM' `
        -ScriptPath $uninstallScriptFull `
        -Arguments $cfg.UninstallArguments `
        -LogPath (Join-Path -Path $outputRoot -ChildPath 'uninstall-system.log') `
        -ExitCodeFile (Join-Path -Path $outputRoot -ChildPath 'uninstall-exitcode.txt')

    $uninstallOk = $allowedCodes -contains $results.Uninstall.ExitCode

    # 5. Post-Uninstall Detection Check (must NOT detect)
    $detectUninstallOk = $true
    if ($cfg.HasDetectionScript -and (Test-Path -LiteralPath $detectPath)) {
        $results.DetectionPostUninstall = Invoke-DetectionCheck -DetectPath $detectPath
        $detectUninstallOk = (-not [bool]$results.DetectionPostUninstall.Detected)
    }

    $results.OverallPassed = ($installOk -and $detectInstallOk -and $pesterOk -and $uninstallOk -and $detectUninstallOk)
}
catch {
    $results.Error = $_.Exception.Message
    $results.OverallPassed = $false
}
finally {
    $results.CompletedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $resultsJsonPath = Join-Path -Path $outputRoot -ChildPath 'sandbox-results.json'
    [System.IO.File]::WriteAllText(
        $resultsJsonPath,
        (ConvertTo-Json -InputObject $results -Depth 10) + [Environment]::NewLine,
        (New-Object System.Text.UTF8Encoding($false))
    )
    Stop-Transcript | Out-Null
}
'@

$bootstrapPath = Join-Path -Path $harnessDir -ChildPath 'bootstrap-sandbox.ps1'
[System.IO.File]::WriteAllText($bootstrapPath, $bootstrapContent, $utf8NoBom)

# Render .wsb XML from template
$templateDir = Join-Path -Path $PSScriptRoot -ChildPath 'templates'
$wsbTemplatePath = Join-Path -Path $templateDir -ChildPath 'sandbox-runner.wsb'
if (-not (Test-Path -LiteralPath $wsbTemplatePath -PathType Leaf)) {
    throw "Sandbox template not found at '$wsbTemplatePath'."
}

$wsbRaw = [System.IO.File]::ReadAllText($wsbTemplatePath)
$wsbRendered = $wsbRaw.
    Replace('{{VGPU}}', $(if ($EnableVGpu) { 'Enable' } else { 'Disable' })).
    Replace('{{NETWORKING}}', $(if ($EnableNetworking) { 'Enable' } else { 'Disable' })).
    Replace('{{MEMORY_MB}}', [string]$MemoryMB).
    Replace('{{PACKAGE_HOST_PATH}}', [System.Security.SecurityElement]::Escape($resolvedPackage)).
    Replace('{{HARNESS_HOST_PATH}}', [System.Security.SecurityElement]::Escape($harnessDir)).
    Replace('{{OUTPUT_HOST_PATH}}', [System.Security.SecurityElement]::Escape($resultsDir))

$wsbOutputPath = Join-Path -Path $resolvedOutputRoot -ChildPath 'sandbox-run.wsb'
[System.IO.File]::WriteAllText($wsbOutputPath, $wsbRendered, $utf8NoBom)

# Validate generated XML and generated bootstrap PowerShell AST
[void]([xml]$wsbRendered)
$bTokens = $null
$bErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($bootstrapPath, [ref]$bTokens, [ref]$bErrors)
if ($bErrors -and $bErrors.Count -gt 0) {
    throw "Generated bootstrap script failed AST parse: $($bErrors[0].Message)"
}

$summary = [PSCustomObject]@{
    Mode               = if ($GenerateOnly) { 'GenerateOnly' } else { 'Execute' }
    WsbPath            = $wsbOutputPath
    BootstrapPath      = $bootstrapPath
    RunConfigPath      = $runConfigPath
    ResultsDirectory   = $resultsDir
    PackagePath        = $resolvedPackage
    InstallScript      = $InstallScript
    HasDetectionScript = $hasDetectionScript
    HasPesterTests     = $hasPesterTests
    Launched           = $false
}

if ($GenerateOnly) {
    $summary
    return
}

# Execute Windows Sandbox if available
$sandboxExe = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsSandbox.exe'
if (-not (Test-Path -LiteralPath $sandboxExe -PathType Leaf)) {
    throw "WindowsSandbox.exe was not found at '$sandboxExe'. Enable the Windows Sandbox optional feature or use -GenerateOnly."
}

$resultsMarker = Join-Path -Path $resultsDir -ChildPath 'sandbox-results.json'
if (Test-Path -LiteralPath $resultsMarker) {
    Remove-Item -LiteralPath $resultsMarker -Force
}

$proc = Start-Process -FilePath $sandboxExe -ArgumentList "`"$wsbOutputPath`"" -PassThru
$summary.Launched = $true

$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $resultsMarker -PathType Leaf) {
        break
    }
    if ($proc.HasExited) {
        break
    }
    Start-Sleep -Seconds 3
}

if (-not (Test-Path -LiteralPath $resultsMarker -PathType Leaf)) {
    throw "Windows Sandbox run finished or timed out after ${TimeoutSeconds}s without writing '$resultsMarker'."
}

$summary
