<#
.SYNOPSIS
    Generates and optionally launches an ephemeral Windows Sandbox test run for a package.

.DESCRIPTION
    Builds a self-contained Windows Sandbox (.wsb) manifest and bootstrap script that:
      1. Mounts the target package directory read-only at C:\Package.
      2. Mounts the generated harness, Pester contract test suite, and optional offline Pester v5
         module read-only at C:\Harness.
      3. Mounts an output directory read-write at C:\TestOutput for logs and structured results.
      4. Executes the package install and uninstall as NT AUTHORITY\SYSTEM via a one-shot
         Windows Scheduled Task (no third-party PsExec download required) with fast-fail
         task-crash detection and immediate-reboot (1641) diagnostics.
      5. Runs optional MECM detection checks (post-install and post-uninstall) capturing STDERR
         separately from STDOUT, runs Pester v5 Tier 1 (PostInstall + PostUninstall) contract
         tests, and runs Tier 2 runtime smoke checks under a temporary non-admin local standard
         user account.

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

.PARAMETER PesterModulePath
    Optional path to a local Pester v5 module folder (or Pester.psd1) to stage offline into
    C:\Harness\Modules\Pester inside Windows Sandbox. When omitted, auto-detects an installed
    local Pester v5 module if present on the host.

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
    [string]$PesterModulePath,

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

# Stage Pester v5 module offline into C:\Harness\Modules\Pester when available
$resolvedPesterModuleDir = $null
if (-not [string]::IsNullOrWhiteSpace($PesterModulePath)) {
    $candidatePath = (Resolve-Path -LiteralPath $PesterModulePath).ProviderPath
    if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
        $candidatePath = Split-Path -Path $candidatePath -Parent
    }
    $manifestCheck = Join-Path -Path $candidatePath -ChildPath 'Pester.psd1'
    if (-not (Test-Path -LiteralPath $manifestCheck -PathType Leaf)) {
        throw "PesterModulePath '$PesterModulePath' does not contain Pester.psd1."
    }
    $resolvedPesterModuleDir = $candidatePath
}
elseif ($hasPesterTests) {
    $localPesterV5 = Get-Module -ListAvailable -Name Pester |
        Where-Object { $_.Version.Major -eq 5 } |
        Sort-Object Version -Descending |
        Select-Object -First 1
    if ($null -eq $localPesterV5) {
        $localPesterV5 = Get-Module -ListAvailable -Name Pester |
            Where-Object { $_.Version.Major -ge 5 } |
            Sort-Object Version -Descending |
            Select-Object -First 1
    }
    if ($null -ne $localPesterV5 -and (Test-Path -LiteralPath $localPesterV5.ModuleBase -PathType Container)) {
        $resolvedPesterModuleDir = $localPesterV5.ModuleBase
    }
}

$hasBundledPester = $false
if ($hasPesterTests -and -not [string]::IsNullOrWhiteSpace($resolvedPesterModuleDir)) {
    $pesterTargetDir = Join-Path -Path $harnessDir -ChildPath 'Modules\Pester'
    if (Test-Path -LiteralPath $pesterTargetDir) {
        Remove-Item -LiteralPath $pesterTargetDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $pesterTargetDir -Force | Out-Null
    Copy-Item -Path (Join-Path -Path $resolvedPesterModuleDir -ChildPath '*') -Destination $pesterTargetDir -Recurse -Force
    $hasBundledPester = Test-Path -LiteralPath (Join-Path -Path $pesterTargetDir -ChildPath 'Pester.psd1') -PathType Leaf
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
$utf8WithBom = New-Object System.Text.UTF8Encoding($true)

# Write harness run configuration JSON
$runConfig = [ordered]@{
    InstallScript      = $InstallScript
    InstallArguments   = $InstallArguments
    UninstallScript    = $UninstallScript
    UninstallArguments = $UninstallArguments
    HasDetectionScript = $hasDetectionScript
    HasPesterTests     = $hasPesterTests
    HasBundledPester   = $hasBundledPester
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
$resultsJsonPath = Join-Path -Path $outputRoot -ChildPath 'sandbox-results.json'
$transcriptPath = Join-Path -Path $outputRoot -ChildPath 'bootstrap-transcript.log'
Start-Transcript -Path $transcriptPath -Force | Out-Null

function Write-SandboxResults {
    param(
        [Parameter(Mandatory = $true)]
        $ResultsObject
    )
    [System.IO.File]::WriteAllText(
        $resultsJsonPath,
        (ConvertTo-Json -InputObject $ResultsObject -Depth 10) + [Environment]::NewLine,
        (New-Object System.Text.UTF8Encoding($false))
    )
}

function Import-PesterV5 {
    $bundledManifest = Join-Path -Path $harnessRoot -ChildPath 'Modules\Pester\Pester.psd1'
    if (Test-Path -LiteralPath $bundledManifest -PathType Leaf) {
        $imported = Import-Module -Name $bundledManifest -Force -PassThru -ErrorAction Stop
        if ($null -ne $imported -and $imported.Version.Major -ge 5) {
            return $bundledManifest
        }
    }

    $installed = Get-Module -ListAvailable -Name Pester |
        Where-Object { $_.Version.Major -eq 5 } |
        Sort-Object Version -Descending |
        Select-Object -First 1
    if ($null -eq $installed) {
        $installed = Get-Module -ListAvailable -Name Pester |
            Where-Object { $_.Version.Major -ge 5 } |
            Sort-Object Version -Descending |
            Select-Object -First 1
    }
    if ($null -ne $installed) {
        $manifestPath = Join-Path -Path $installed.ModuleBase -ChildPath 'Pester.psd1'
        Import-Module -Name $manifestPath -Force -ErrorAction Stop
        return $manifestPath
    }

    return $null
}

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
    $taskStartTime = (Get-Date).AddSeconds(-2)
    $sawRunning = $false
    $taskCrashed = $false
    $timedOut = $false
    $lastTaskResult = $null
    $diagnostic = $null

    try {
        Start-ScheduledTask -TaskName $TaskName
        while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
            Start-Sleep -Seconds 2
            $task = Get-ScheduledTask -TaskName $TaskName
            $taskInfo = Get-ScheduledTaskInfo -TaskName $TaskName
            $lastTaskResult = $taskInfo.LastTaskResult

            if ($task.State -eq 'Running') {
                $sawRunning = $true
                continue
            }

            if (Test-Path -LiteralPath $ExitCodeFile) {
                break
            }

            $hasRun = $sawRunning -or ($null -ne $taskInfo.LastRunTime -and $taskInfo.LastRunTime -ge $taskStartTime)
            if ($hasRun) {
                # Brief grace window in case exit code file is still flushing
                Start-Sleep -Seconds 2
                if (Test-Path -LiteralPath $ExitCodeFile) {
                    break
                }
                $taskCrashed = $true
                $diagnostic = "Scheduled task '$TaskName' terminated unexpectedly without writing an exit code (State=$($task.State), LastTaskResult=$lastTaskResult)."
                break
            }

            if ($sw.Elapsed.TotalSeconds -ge 30) {
                $taskCrashed = $true
                $diagnostic = "Scheduled task '$TaskName' failed to start within 30s (State=$($task.State), LastTaskResult=$lastTaskResult)."
                break
            }
        }

        if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec -and -not (Test-Path -LiteralPath $ExitCodeFile) -and -not $taskCrashed) {
            $timedOut = $true
            $diagnostic = "Scheduled task '$TaskName' timed out after ${TimeoutSec}s (possible interactive prompt in Session 0)."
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

    if ($recordedExit -eq 1641) {
        $diagnostic = 'Exit code 1641 (ERROR_SUCCESS_REBOOT_INITIATED): installer initiated an immediate reboot. Add /norestart or REBOOT=ReallySuppress to prevent premature sandbox termination.'
    }
    elseif ($recordedExit -eq 3010 -and [string]::IsNullOrWhiteSpace($diagnostic)) {
        $diagnostic = 'Exit code 3010 (ERROR_SUCCESS_REBOOT_REQUIRED): installation succeeded and requested a soft reboot.'
    }

    return [PSCustomObject]@{
        Context         = 'NT AUTHORITY\SYSTEM'
        ExitCode        = $recordedExit
        DurationSeconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        LogFile         = $LogPath
        LastTaskResult  = $lastTaskResult
        TaskCrashed     = $taskCrashed
        TimedOut        = $timedOut
        Diagnostic      = $diagnostic
    }
}

function Invoke-DetectionCheck {
    param([Parameter(Mandatory = $true)][string]$DetectPath)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$DetectPath`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $exitCode = [int]$proc.ExitCode
        $stdoutText = $stdoutTask.GetAwaiter().GetResult().Trim()
        $stderrText = $stderrTask.GetAwaiter().GetResult().Trim()
    }
    finally {
        $proc.Dispose()
    }

    $hasError = ($exitCode -ne 0) -or (-not [string]::IsNullOrWhiteSpace($stderrText))
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Stdout   = $stdoutText
        Stderr   = $stderrText
        HasError = $hasError
        Detected = ((-not $hasError) -and (-not [string]::IsNullOrWhiteSpace($stdoutText)))
    }
}

function New-RandomComplexPassword {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 20
        $rng.GetBytes($bytes)
        $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%^&*'
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('Aa1!')
        foreach ($b in $bytes) {
            [void]$sb.Append($chars[$b % $chars.Length])
        }
        return $sb.ToString()
    }
    finally {
        $rng.Dispose()
    }
}

function Invoke-Tier2AsStandardUser {
    param(
        [Parameter(Mandatory = $true)][string]$PesterScriptPath,
        [Parameter(Mandatory = $true)][string]$PesterManifestPath,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][string]$ResultsPath,
        [Parameter(Mandatory = $true)][string]$FinalXmlPath
    )

    $smokeUser = 'WinPkgSmokeUser'
    $plainPwd = New-RandomComplexPassword
    $securePwd = ConvertTo-SecureString -String $plainPwd -AsPlainText -Force
    $tier2StageDir = 'C:\Temp\WinPkgTier2'
    $summaryFile = Join-Path -Path $tier2StageDir -ChildPath 'tier2-summary.json'
    $stageXmlPath = Join-Path -Path $tier2StageDir -ChildPath 'pester-tier2-results.xml'
    $runnerPath = Join-Path -Path $tier2StageDir -ChildPath 'run-tier2-smoke.ps1'

    $userCreated = $false
    try {
        if (Test-Path -LiteralPath $tier2StageDir) {
            Remove-Item -LiteralPath $tier2StageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        New-Item -ItemType Directory -Path $tier2StageDir -Force | Out-Null

        if (Get-Command -Name 'New-LocalUser' -ErrorAction SilentlyContinue) {
            if (Get-LocalUser -Name $smokeUser -ErrorAction SilentlyContinue) {
                Remove-LocalUser -Name $smokeUser -ErrorAction SilentlyContinue
            }
            New-LocalUser -Name $smokeUser -Password $securePwd -FullName 'WinPkgAI Standard Smoke User' -PasswordNeverExpires -UserMayNotChangePassword | Out-Null
            $userCreated = $true
            Add-LocalGroupMember -Group 'Users' -Member $smokeUser -ErrorAction SilentlyContinue
            Remove-LocalGroupMember -Group 'Administrators' -Member $smokeUser -ErrorAction SilentlyContinue
        }
        else {
            & net.exe user $smokeUser $plainPwd /add /y | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to create temporary standard user '$smokeUser' via net.exe (exit $LASTEXITCODE)."
            }
            $userCreated = $true
            & net.exe localgroup Users $smokeUser /add | Out-Null
            & net.exe localgroup Administrators $smokeUser /delete 2>$null | Out-Null
        }

        & icacls.exe $tier2StageDir /grant "${smokeUser}:(OI)(CI)M" /Q | Out-Null
        & icacls.exe $harnessRoot /grant "${smokeUser}:(OI)(CI)RX" /Q 2>$null | Out-Null

        $escapedManifest = $PesterManifestPath.Replace("'", "''")
        $escapedPesterScript = $PesterScriptPath.Replace("'", "''")
        $escapedConfig = $ConfigPath.Replace("'", "''")
        $escapedResults = $ResultsPath.Replace("'", "''")
        $escapedXml = $stageXmlPath.Replace("'", "''")
        $escapedSummary = $summaryFile.Replace("'", "''")

        $runnerBody = @"
`$ErrorActionPreference = 'Stop'
`$summary = [ordered]@{
    Context    = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    IsAdmin    = (New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    Passed     = 0
    Failed     = 1
    Skipped    = 0
    ResultsXml = '$escapedXml'
    Error      = `$null
}
try {
    Import-Module -Name '$escapedManifest' -Force -ErrorAction Stop
    `$containerData = @{
        ConfigPath  = '$escapedConfig'
        ResultsPath = '$escapedResults'
        Phase       = 'PostInstall'
    }
    `$container = New-PesterContainer -Path '$escapedPesterScript' -Data `$containerData
    `$pCfg = New-PesterConfiguration
    `$pCfg.Run.Container = `$container
    `$pCfg.Run.PassThru = `$true
    `$pCfg.Filter.Tag = @('Tier2')
    `$pCfg.TestResult.Enabled = `$true
    `$pCfg.TestResult.OutputPath = '$escapedXml'
    `$pRun = Invoke-Pester -Configuration `$pCfg
    `$summary.Passed = `$pRun.PassedCount
    `$summary.Failed = `$pRun.FailedCount
    `$summary.Skipped = `$pRun.SkippedCount
}
catch {
    `$summary.Error = `$_.Exception.Message
}
finally {
    [System.IO.File]::WriteAllText(
        '$escapedSummary',
        (ConvertTo-Json -InputObject `$summary -Depth 5) + [Environment]::NewLine,
        (New-Object System.Text.UTF8Encoding(`$false))
    )
}
"@
        [System.IO.File]::WriteAllText($runnerPath, $runnerBody, (New-Object System.Text.UTF8Encoding($true)))

        $cred = New-Object System.Management.Automation.PSCredential("$env:COMPUTERNAME\$smokeUser", $securePwd)
        $proc = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$runnerPath`"" `
            -Credential $cred `
            -WorkingDirectory $tier2StageDir `
            -WindowStyle Hidden `
            -Wait `
            -PassThru

        if (Test-Path -LiteralPath $stageXmlPath -PathType Leaf) {
            Copy-Item -LiteralPath $stageXmlPath -Destination $FinalXmlPath -Force
        }

        if (Test-Path -LiteralPath $summaryFile -PathType Leaf) {
            $parsed = Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
            return [ordered]@{
                Context    = $parsed.Context
                IsAdmin    = [bool]$parsed.IsAdmin
                Passed     = [int]$parsed.Passed
                Failed     = [int]$parsed.Failed
                Skipped    = [int]$parsed.Skipped
                ResultsXml = $FinalXmlPath
                Error      = $parsed.Error
            }
        }

        return [ordered]@{
            Context    = "$env:COMPUTERNAME\$smokeUser"
            IsAdmin    = $false
            Passed     = 0
            Failed     = 1
            Skipped    = 0
            ResultsXml = $FinalXmlPath
            Error      = "Non-admin Tier 2 process exited (code $($proc.ExitCode)) without producing tier2-summary.json."
        }
    }
    catch {
        return [ordered]@{
            Context    = "$env:COMPUTERNAME\$smokeUser"
            IsAdmin    = $false
            Passed     = 0
            Failed     = 1
            Skipped    = 0
            ResultsXml = $FinalXmlPath
            Error      = $_.Exception.Message
        }
    }
    finally {
        if ($userCreated) {
            if (Get-Command -Name 'Remove-LocalUser' -ErrorAction SilentlyContinue) {
                Remove-LocalUser -Name $smokeUser -ErrorAction SilentlyContinue
            }
            else {
                & net.exe user $smokeUser /delete 2>$null | Out-Null
            }
        }
        if (Test-Path -LiteralPath $tier2StageDir) {
            Remove-Item -LiteralPath $tier2StageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$results = [ordered]@{
    StartedAtUtc           = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    CompletedAtUtc         = $null
    Install                = $null
    DetectionPostInstall   = $null
    PesterTier1And2        = $null
    PesterTier2NonAdmin    = $null
    Uninstall              = $null
    DetectionPostUninstall = $null
    PesterPostUninstall    = $null
    OverallPassed          = $false
}

try {
    $cfg = Get-Content -LiteralPath (Join-Path -Path $harnessRoot -ChildPath 'run-config.json') -Raw | ConvertFrom-Json
    $allowedCodes = @($cfg.AllowedExitCodes | ForEach-Object { [int]$_ })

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

    $installOk = ($allowedCodes -contains [int]$results.Install.ExitCode) -and (-not [bool]$results.Install.TaskCrashed) -and (-not [bool]$results.Install.TimedOut)

    # 2. Post-Install Detection Check
    $detectPath = Join-Path -Path $harnessRoot -ChildPath 'Detect-Application.ps1'
    $detectInstallOk = $true
    if ($cfg.HasDetectionScript -and (Test-Path -LiteralPath $detectPath)) {
        $results.DetectionPostInstall = Invoke-DetectionCheck -DetectPath $detectPath
        $detectInstallOk = [bool]$results.DetectionPostInstall.Detected -and (-not [bool]$results.DetectionPostInstall.HasError)
    }

    # Write intermediate sandbox-results.json BEFORE Step 3 invokes Pester so contract tests can read Install exit code
    Write-SandboxResults -ResultsObject $results

    # 3. Tier 1 & Tier 2 Pester Contract Tests (PostInstall)
    $pesterOk = $true
    $pesterPostUninstallOk = $true
    $pesterScript = Join-Path -Path $harnessRoot -ChildPath 'Package.Contract.Tests.ps1'
    $pesterConfigPath = Join-Path -Path $harnessRoot -ChildPath 'test-config.json'
    $hasContractFile = Test-Path -LiteralPath $pesterConfigPath -PathType Leaf
    $pesterManifestPath = $null

    if ($cfg.HasPesterTests -and (Test-Path -LiteralPath $pesterScript)) {
        $pesterManifestPath = Import-PesterV5
        if (-not [string]::IsNullOrWhiteSpace($pesterManifestPath)) {
            $pesterXmlPath = Join-Path -Path $outputRoot -ChildPath 'pester-results.xml'
            $containerData = @{
                ConfigPath  = if ($hasContractFile) { $pesterConfigPath } else { '' }
                ResultsPath = $resultsJsonPath
                Phase       = 'PostInstall'
            }
            $container = New-PesterContainer -Path $pesterScript -Data $containerData
            $pCfg = New-PesterConfiguration
            $pCfg.Run.Container = $container
            $pCfg.Run.PassThru = $true
            $pCfg.Filter.Tag = @('Tier1')
            $pCfg.TestResult.Enabled = $true
            $pCfg.TestResult.OutputPath = $pesterXmlPath
            $pRun = Invoke-Pester -Configuration $pCfg

            $tier1Passed = [int]$pRun.PassedCount
            $tier1Failed = [int]$pRun.FailedCount
            $tier1Skipped = [int]$pRun.SkippedCount

            $tier2Passed = 0
            $tier2Failed = 0
            $tier2Skipped = 0
            $tier2Ok = $true

            # Run Tier 2 SmokeTest under a dedicated non-admin standard local user when configured
            if ($hasContractFile) {
                $contractObj = Get-Content -LiteralPath $pesterConfigPath -Raw | ConvertFrom-Json
                if ($null -ne $contractObj.PSObject.Properties['SmokeTest'] -and $null -ne $contractObj.SmokeTest) {
                    $tier2XmlPath = Join-Path -Path $outputRoot -ChildPath 'pester-tier2-results.xml'
                    $results.PesterTier2NonAdmin = Invoke-Tier2AsStandardUser `
                        -PesterScriptPath $pesterScript `
                        -PesterManifestPath $pesterManifestPath `
                        -ConfigPath $pesterConfigPath `
                        -ResultsPath $resultsJsonPath `
                        -FinalXmlPath $tier2XmlPath

                    $tier2Passed = [int]$results.PesterTier2NonAdmin.Passed
                    $tier2Failed = [int]$results.PesterTier2NonAdmin.Failed
                    $tier2Skipped = [int]$results.PesterTier2NonAdmin.Skipped
                    $tier2Ok = ($tier2Failed -eq 0) -and (-not [bool]$results.PesterTier2NonAdmin.IsAdmin) -and ([string]::IsNullOrWhiteSpace([string]$results.PesterTier2NonAdmin.Error))
                }
            }

            $results.PesterTier1And2 = [ordered]@{
                Status     = if (($tier1Failed + $tier2Failed) -eq 0 -and $tier2Ok) { 'Passed' } else { 'Failed' }
                Passed     = ($tier1Passed + $tier2Passed)
                Failed     = ($tier1Failed + $tier2Failed)
                Skipped    = ($tier1Skipped + $tier2Skipped)
                ResultsXml = $pesterXmlPath
            }
            $pesterOk = ($tier1Failed -eq 0) -and $tier2Ok
        }
        else {
            $results.PesterTier1And2 = [ordered]@{
                Status  = 'PesterUnavailable'
                Passed  = 0
                Failed  = 1
                Skipped = 0
                Error   = 'Pester v5 is required for contract tests but was not staged in C:\Harness\Modules\Pester or installed in the sandbox.'
            }
            $pesterOk = $false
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

    $uninstallOk = ($allowedCodes -contains [int]$results.Uninstall.ExitCode) -and (-not [bool]$results.Uninstall.TaskCrashed) -and (-not [bool]$results.Uninstall.TimedOut)

    # 5. Post-Uninstall Detection Check (must NOT detect and must NOT error)
    $detectUninstallOk = $true
    if ($cfg.HasDetectionScript -and (Test-Path -LiteralPath $detectPath)) {
        $results.DetectionPostUninstall = Invoke-DetectionCheck -DetectPath $detectPath
        $detectUninstallOk = (-not [bool]$results.DetectionPostUninstall.Detected) -and (-not [bool]$results.DetectionPostUninstall.HasError)
    }

    # Update intermediate sandbox-results.json after Step 4/5 BEFORE Step 6 PostUninstall Pester
    Write-SandboxResults -ResultsObject $results

    # 6. Post-Uninstall Pester Contract Tests
    if ($cfg.HasPesterTests -and (Test-Path -LiteralPath $pesterScript)) {
        if (-not [string]::IsNullOrWhiteSpace($pesterManifestPath)) {
            $postUninstallXmlPath = Join-Path -Path $outputRoot -ChildPath 'pester-postuninstall-results.xml'
            $postUninstallData = @{
                ConfigPath  = if ($hasContractFile) { $pesterConfigPath } else { '' }
                ResultsPath = $resultsJsonPath
                Phase       = 'PostUninstall'
            }
            $postContainer = New-PesterContainer -Path $pesterScript -Data $postUninstallData
            $puCfg = New-PesterConfiguration
            $puCfg.Run.Container = $postContainer
            $puCfg.Run.PassThru = $true
            $puCfg.TestResult.Enabled = $true
            $puCfg.TestResult.OutputPath = $postUninstallXmlPath
            $puRun = Invoke-Pester -Configuration $puCfg
            $results.PesterPostUninstall = [ordered]@{
                Status     = if ($puRun.FailedCount -eq 0) { 'Passed' } else { 'Failed' }
                Passed     = [int]$puRun.PassedCount
                Failed     = [int]$puRun.FailedCount
                Skipped    = [int]$puRun.SkippedCount
                ResultsXml = $postUninstallXmlPath
            }
            $pesterPostUninstallOk = ($puRun.FailedCount -eq 0)
        }
        else {
            $results.PesterPostUninstall = [ordered]@{
                Status  = 'PesterUnavailable'
                Passed  = 0
                Failed  = 1
                Skipped = 0
                Error   = 'Pester v5 is unavailable; PostUninstall contract tests could not run.'
            }
            $pesterPostUninstallOk = $false
        }
    }

    $results.OverallPassed = ($installOk -and $detectInstallOk -and $pesterOk -and $uninstallOk -and $detectUninstallOk -and $pesterPostUninstallOk)
}
catch {
    $results.Error = $_.Exception.Message
    $results.OverallPassed = $false
}
finally {
    $results.CompletedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-SandboxResults -ResultsObject $results
    Stop-Transcript | Out-Null
}
'@

$bootstrapPath = Join-Path -Path $harnessDir -ChildPath 'bootstrap-sandbox.ps1'
[System.IO.File]::WriteAllText($bootstrapPath, $bootstrapContent, $utf8WithBom)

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
    HasBundledPester   = $hasBundledPester
    Launched           = $false
    OverallPassed      = $null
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

$completedResults = $null
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
try {
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $resultsMarker -PathType Leaf) {
            try {
                $rawJson = [System.IO.File]::ReadAllText($resultsMarker)
                if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
                    $parsedResults = $rawJson | ConvertFrom-Json
                    if ($null -ne $parsedResults.PSObject.Properties['CompletedAtUtc'] -and -not [string]::IsNullOrWhiteSpace([string]$parsedResults.CompletedAtUtc)) {
                        $completedResults = $parsedResults
                        break
                    }
                }
            }
            catch {
                # Intermediate file may still be flushing; retry on next poll interval
                Write-Verbose "Waiting for completed sandbox-results.json: $($_.Exception.Message)"
            }
        }
        if ($proc.HasExited) {
            break
        }
        Start-Sleep -Seconds 3
    }
}
finally {
    if (-not $proc.HasExited) {
        $null = $proc.CloseMainWindow()
        Start-Sleep -Seconds 3
        if (-not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

if ($null -eq $completedResults -and (Test-Path -LiteralPath $resultsMarker -PathType Leaf)) {
    $completedResults = [System.IO.File]::ReadAllText($resultsMarker) | ConvertFrom-Json
}

if ($null -eq $completedResults) {
    throw "Windows Sandbox run finished or timed out after ${TimeoutSeconds}s without writing '$resultsMarker'."
}

$summary.OverallPassed = [bool]$completedResults.OverallPassed
$summary

if (-not $summary.OverallPassed) {
    Write-Error "Windows Sandbox verification failed (OverallPassed = false). Inspect '$resultsMarker' and logs in '$resultsDir'."
    exit 1
}
