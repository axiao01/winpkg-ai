<#
.SYNOPSIS
    Parameterized Pester v5 contract & smoke test suite for enterprise Windows packages.

.DESCRIPTION
    Implements Tier 1 (Deployment Contract) and Tier 2 (Non-Admin Runtime Smoke) verification
    designed to run inside Windows Sandbox or an ephemeral VM via Invoke-SandboxTest.ps1.

    Supply a JSON contract file via -ConfigPath with the following optional fields:
      {
        "AppName": "SampleApp-MSI",
        "ExpectedVersion": "2.4.0",
        "AllowedExitCodes": [0, 3010],
        "ExpectedFiles": [
          { "Path": "C:\\Program Files\\SampleApp\\app.exe", "MinVersion": "2.4.0" }
        ],
        "ExpectedServices": [
          { "Name": "SampleAppSvc", "StartType": "Automatic", "Status": "Running" }
        ],
        "ExpectedShortcuts": [
          "C:\\ProgramData\\Microsoft\\Windows\\Start Menu\\Programs\\SampleApp.lnk"
        ],
        "RegistryTattoo": {
          "Path": "HKLM:\\SOFTWARE\\Contoso\\Packages\\SampleApp-MSI",
          "Properties": { "Version": "2.4.0" }
        },
        "DetectionScriptPath": "C:\\Harness\\Detect-Application.ps1",
        "SmokeTest": {
          "ExecutablePath": "C:\\Program Files\\SampleApp\\app.exe",
          "Arguments": "",
          "StabilitySeconds": 5,
          "CliCheckArguments": "--version",
          "ExpectedCliOutputPattern": "2\\.4\\.0",
          "ConfigFilePath": "C:\\ProgramData\\SampleApp\\settings.ini"
        }
      }

.PARAMETER ConfigPath
    Path to the package contract JSON configuration file.

.PARAMETER ResultsPath
    Optional path to sandbox-results.json containing install/uninstall exit codes recorded
    under NT AUTHORITY\SYSTEM.

.PARAMETER Phase
    Test phase to execute: PostInstall (default) or PostUninstall.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath,

    [Parameter(Mandatory = $false)]
    [string]$ResultsPath,

    [Parameter(Mandatory = $false)]
    [ValidateSet('PostInstall', 'PostUninstall')]
    [string]$Phase = 'PostInstall'
)

BeforeDiscovery {
    $script:Contract = $null
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath) -and (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        $script:Contract = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    }

    $script:SandboxResults = $null
    if (-not [string]::IsNullOrWhiteSpace($ResultsPath) -and (Test-Path -LiteralPath $ResultsPath -PathType Leaf)) {
        $script:SandboxResults = Get-Content -LiteralPath $ResultsPath -Raw | ConvertFrom-Json
    }

    $script:HasInstallResult = (
        $null -ne $script:SandboxResults -and
        $null -ne $script:SandboxResults.PSObject.Properties['Install'] -and
        $null -ne $script:SandboxResults.Install
    )
    $script:HasUninstallResult = (
        $null -ne $script:SandboxResults -and
        $null -ne $script:SandboxResults.PSObject.Properties['Uninstall'] -and
        $null -ne $script:SandboxResults.Uninstall
    )
    $script:HasExpectedFiles = (
        $null -ne $script:Contract -and
        $null -ne $script:Contract.PSObject.Properties['ExpectedFiles'] -and
        @($script:Contract.ExpectedFiles).Count -gt 0
    )
    $script:HasExpectedServices = (
        $null -ne $script:Contract -and
        $null -ne $script:Contract.PSObject.Properties['ExpectedServices'] -and
        @($script:Contract.ExpectedServices).Count -gt 0
    )
    $script:HasExpectedShortcuts = (
        $null -ne $script:Contract -and
        $null -ne $script:Contract.PSObject.Properties['ExpectedShortcuts'] -and
        @($script:Contract.ExpectedShortcuts).Count -gt 0
    )
    $script:HasRegistryTattoo = (
        $null -ne $script:Contract -and
        $null -ne $script:Contract.PSObject.Properties['RegistryTattoo'] -and
        $null -ne $script:Contract.RegistryTattoo
    )
    $script:HasDetectionScript = (
        $null -ne $script:Contract -and
        $null -ne $script:Contract.PSObject.Properties['DetectionScriptPath'] -and
        -not [string]::IsNullOrWhiteSpace([string]$script:Contract.DetectionScriptPath) -and
        (Test-Path -LiteralPath $script:Contract.DetectionScriptPath -PathType Leaf)
    )
    $script:HasSmokeTest = (
        $null -ne $script:Contract -and
        $null -ne $script:Contract.PSObject.Properties['SmokeTest'] -and
        $null -ne $script:Contract.SmokeTest
    )
    $script:HasSmokeExecutable = (
        $script:HasSmokeTest -and
        $null -ne $script:Contract.SmokeTest.PSObject.Properties['ExecutablePath'] -and
        -not [string]::IsNullOrWhiteSpace([string]$script:Contract.SmokeTest.ExecutablePath)
    )
    $script:HasSmokeCliCheck = (
        $script:HasSmokeExecutable -and
        $null -ne $script:Contract.SmokeTest.PSObject.Properties['CliCheckArguments'] -and
        (
            ($script:Contract.SmokeTest.CliCheckArguments -is [System.Array] -and @($script:Contract.SmokeTest.CliCheckArguments).Count -gt 0) -or
            (-not [string]::IsNullOrWhiteSpace([string]$script:Contract.SmokeTest.CliCheckArguments))
        )
    )
    $script:HasSmokeConfigFile = (
        $script:HasSmokeTest -and
        $null -ne $script:Contract.SmokeTest.PSObject.Properties['ConfigFilePath'] -and
        -not [string]::IsNullOrWhiteSpace([string]$script:Contract.SmokeTest.ConfigFilePath)
    )
}

BeforeAll {
    function ConvertTo-NormalizedVersion {
        param(
            [Parameter(Mandatory = $false)]
            [string]$VersionString
        )
        if ([string]::IsNullOrWhiteSpace($VersionString)) {
            return $null
        }
        $normalized = $VersionString.Trim() -replace '\s*,\s*', '.'
        if ($normalized -match '^\s*[vV]?(\d+(?:\.\d+){0,3})') {
            $parts = $Matches[1].Split('.')
            $nums = New-Object int[] 4
            for ($i = 0; $i -lt 4; $i++) {
                if ($i -lt $parts.Length) {
                    $parsed = 0
                    if (-not [int]::TryParse($parts[$i], [ref]$parsed)) {
                        return $null
                    }
                    $nums[$i] = $parsed
                }
                else {
                    $nums[$i] = 0
                }
            }
            return (New-Object System.Version($nums[0], $nums[1], $nums[2], $nums[3]))
        }
        return $null
    }

    function Split-CommandArgument {
        param(
            [Parameter(Mandatory = $false)]
            $RawArguments
        )
        if ($null -eq $RawArguments) {
            return @()
        }
        if ($RawArguments -is [System.Array]) {
            return @($RawArguments | ForEach-Object { [string]$_ } | Where-Object { $_ -ne '' })
        }
        $text = [string]$RawArguments
        if ([string]::IsNullOrWhiteSpace($text)) {
            return @()
        }

        $result = New-Object System.Collections.Generic.List[string]
        $current = New-Object System.Text.StringBuilder
        $inSingle = $false
        $inDouble = $false

        for ($i = 0; $i -lt $text.Length; $i++) {
            $ch = $text[$i]
            if ($ch -eq '"' -and -not $inSingle) {
                $inDouble = -not $inDouble
                continue
            }
            if ($ch -eq "'" -and -not $inDouble) {
                $inSingle = -not $inSingle
                continue
            }
            if ([char]::IsWhiteSpace($ch) -and -not $inSingle -and -not $inDouble) {
                if ($current.Length -gt 0) {
                    $result.Add($current.ToString())
                    [void]$current.Clear()
                }
                continue
            }
            [void]$current.Append($ch)
        }
        if ($current.Length -gt 0) {
            $result.Add($current.ToString())
        }
        return $result.ToArray()
    }

    function Invoke-DetectionScriptProcess {
        param(
            [Parameter(Mandatory = $true)]
            [string]$ScriptPath
        )
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            return [PSCustomObject]@{
                ExitCode = $proc.ExitCode
                Stdout   = $outTask.GetAwaiter().GetResult().Trim()
                Stderr   = $errTask.GetAwaiter().GetResult().Trim()
            }
        }
        finally {
            $proc.Dispose()
        }
    }

    $script:Contract = $null
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath) -and (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        $script:Contract = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    }

    $script:SandboxResults = $null
    if (-not [string]::IsNullOrWhiteSpace($ResultsPath) -and (Test-Path -LiteralPath $ResultsPath -PathType Leaf)) {
        $script:SandboxResults = Get-Content -LiteralPath $ResultsPath -Raw | ConvertFrom-Json
    }

    $script:AllowedExitCodes = @(0, 3010)
    if ($null -ne $script:Contract -and $null -ne $script:Contract.PSObject.Properties['AllowedExitCodes']) {
        $script:AllowedExitCodes = @($script:Contract.AllowedExitCodes | ForEach-Object { [int]$_ })
    }

    $script:TestStartTime = (Get-Date).AddMinutes(-1)
}

Describe 'Tier 1: Deployment Contract' -Tag 'Tier1' {
    Context 'Post-Install Verification' -Skip:($Phase -ne 'PostInstall') {
        It 'Completed SYSTEM install with an allowed exit code (0 or 3010)' -Skip:(-not $script:HasInstallResult) {
            $script:AllowedExitCodes | Should -Contain ([int]$script:SandboxResults.Install.ExitCode)
        }

        It 'Installed all expected files and versions' -Skip:(-not $script:HasExpectedFiles) {
            foreach ($fileSpec in @($script:Contract.ExpectedFiles)) {
                Test-Path -LiteralPath $fileSpec.Path -PathType Leaf | Should -BeTrue -Because "expected file '$($fileSpec.Path)' must exist after install"
                if ($null -ne $fileSpec.PSObject.Properties['MinVersion'] -and -not [string]::IsNullOrWhiteSpace([string]$fileSpec.MinVersion)) {
                    $verInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($fileSpec.Path)
                    $rawVer = if (-not [string]::IsNullOrWhiteSpace($verInfo.FileVersion)) { $verInfo.FileVersion } else { $verInfo.ProductVersion }
                    $actualVer = ConvertTo-NormalizedVersion -VersionString $rawVer
                    $minVer = ConvertTo-NormalizedVersion -VersionString ([string]$fileSpec.MinVersion)
                    $actualVer | Should -Not -BeNullOrEmpty -Because "file '$($fileSpec.Path)' must report a parseable version (got '$rawVer')"
                    $minVer | Should -Not -BeNullOrEmpty -Because "MinVersion '$($fileSpec.MinVersion)' must be a valid version string"
                    ($actualVer -ge $minVer) | Should -BeTrue -Because "file '$($fileSpec.Path)' version '$actualVer' (raw '$rawVer') must be >= '$minVer'"
                }
            }
        }

        It 'Configured all expected Windows services' -Skip:(-not $script:HasExpectedServices) {
            foreach ($svcSpec in @($script:Contract.ExpectedServices)) {
                $svc = Get-Service -Name $svcSpec.Name -ErrorAction SilentlyContinue
                $svc | Should -Not -BeNullOrEmpty -Because "service '$($svcSpec.Name)' must be registered"
                if ($null -ne $svcSpec.PSObject.Properties['StartType'] -and -not [string]::IsNullOrWhiteSpace([string]$svcSpec.StartType)) {
                    $expectedStartType = [string]$svcSpec.StartType
                    if ($expectedStartType -ieq 'AutomaticDelayedStart') {
                        $svc.StartType.ToString() | Should -Be 'Automatic' -Because "service '$($svcSpec.Name)' must have StartType Automatic for delayed start"
                        $svcRegPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$($svcSpec.Name)"
                        $delayedVal = (Get-ItemProperty -LiteralPath $svcRegPath -Name 'DelayedAutostart' -ErrorAction SilentlyContinue).DelayedAutostart
                        [int]$delayedVal | Should -Be 1 -Because "service '$($svcSpec.Name)' must have DelayedAutostart enabled"
                    }
                    else {
                        $svc.StartType.ToString() | Should -Be $expectedStartType -Because "service '$($svcSpec.Name)' must have StartType '$expectedStartType'"
                    }
                }
                if ($null -ne $svcSpec.PSObject.Properties['Status'] -and -not [string]::IsNullOrWhiteSpace([string]$svcSpec.Status)) {
                    $svc.Status.ToString() | Should -Be ([string]$svcSpec.Status)
                }
            }
        }

        It 'Created all expected shortcuts with valid targets' -Skip:(-not $script:HasExpectedShortcuts) {
            $wshShell = New-Object -ComObject WScript.Shell
            try {
                foreach ($shortcutEntry in @($script:Contract.ExpectedShortcuts)) {
                    $lnkPath = if ($shortcutEntry -is [string]) { $shortcutEntry } else { [string]$shortcutEntry.Path }
                    Test-Path -LiteralPath $lnkPath -PathType Leaf | Should -BeTrue -Because "shortcut '$lnkPath' must exist"

                    if ([System.IO.Path]::GetExtension($lnkPath) -ieq '.lnk') {
                        $shortcut = $wshShell.CreateShortcut($lnkPath)
                        $rawTarget = [string]$shortcut.TargetPath
                        $rawTarget | Should -Not -BeNullOrEmpty -Because "shortcut '$lnkPath' must specify a TargetPath"
                        $expandedTarget = [Environment]::ExpandEnvironmentVariables($rawTarget)
                        Test-Path -LiteralPath $expandedTarget | Should -BeTrue -Because "shortcut '$lnkPath' target '$expandedTarget' must exist"

                        if ($shortcutEntry -isnot [string] -and $null -ne $shortcutEntry.PSObject.Properties['TargetPath'] -and -not [string]::IsNullOrWhiteSpace([string]$shortcutEntry.TargetPath)) {
                            $expectedTarget = [Environment]::ExpandEnvironmentVariables([string]$shortcutEntry.TargetPath)
                            $expandedTarget | Should -Be $expectedTarget -Because "shortcut '$lnkPath' target must match expected path"
                        }
                    }
                }
            }
            finally {
                [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($wshShell)
            }
        }

        It 'Wrote custom enterprise registry tattoo key and expected properties' -Skip:(-not $script:HasRegistryTattoo) {
            $tattooPath = $script:Contract.RegistryTattoo.Path
            Test-Path -LiteralPath $tattooPath | Should -BeTrue -Because "registry tattoo '$tattooPath' must exist"
            $regObj = Get-ItemProperty -LiteralPath $tattooPath
            if ($null -ne $script:Contract.RegistryTattoo.PSObject.Properties['Properties']) {
                foreach ($prop in $script:Contract.RegistryTattoo.Properties.PSObject.Properties) {
                    $regObj.($prop.Name) | Should -Be $prop.Value
                }
            }
        }

        It 'Passed MECM/Intune detection script with non-empty STDOUT, empty STDERR, and exit code 0' -Skip:(-not $script:HasDetectionScript) {
            $det = Invoke-DetectionScriptProcess -ScriptPath $script:Contract.DetectionScriptPath
            $det.ExitCode | Should -Be 0 -Because "detection script must exit 0 (stderr: '$($det.Stderr)')"
            $det.Stderr | Should -BeNullOrEmpty -Because 'detection script must not emit STDERR'
            $det.Stdout | Should -Not -BeNullOrEmpty -Because 'detection script must emit non-empty STDOUT when installed'
        }
    }

    Context 'Post-Uninstall Verification' -Skip:($Phase -ne 'PostUninstall') {
        It 'Completed SYSTEM uninstall with an allowed exit code (0 or 3010)' -Skip:(-not $script:HasUninstallResult) {
            $script:AllowedExitCodes | Should -Contain ([int]$script:SandboxResults.Uninstall.ExitCode)
        }

        It 'Removed primary application files' -Skip:(-not $script:HasExpectedFiles) {
            foreach ($fileSpec in @($script:Contract.ExpectedFiles)) {
                Test-Path -LiteralPath $fileSpec.Path | Should -BeFalse -Because "file '$($fileSpec.Path)' should be removed on uninstall"
            }
        }

        It 'Removed custom enterprise registry tattoo key' -Skip:(-not $script:HasRegistryTattoo) {
            Test-Path -LiteralPath $script:Contract.RegistryTattoo.Path | Should -BeFalse
        }

        It 'Returns empty STDOUT and empty STDERR from MECM/Intune detection script after uninstall' -Skip:(-not $script:HasDetectionScript) {
            $det = Invoke-DetectionScriptProcess -ScriptPath $script:Contract.DetectionScriptPath
            $det.ExitCode | Should -Be 0 -Because "detection script must exit 0 after uninstall (stderr: '$($det.Stderr)')"
            $det.Stderr | Should -BeNullOrEmpty -Because 'detection script must not emit STDERR after uninstall'
            $det.Stdout | Should -BeNullOrEmpty -Because 'detection script must emit empty STDOUT after uninstall'
        }
    }
}

Describe 'Tier 2: Non-Admin Runtime Smoke' -Tag 'Tier2' -Skip:($Phase -ne 'PostInstall' -or -not $script:HasSmokeTest) {
    It 'Launches cleanly and stays stable without crashing' -Skip:(-not $script:HasSmokeExecutable) {
        $exePath = $script:Contract.SmokeTest.ExecutablePath
        Test-Path -LiteralPath $exePath -PathType Leaf | Should -BeTrue

        $stabilitySec = if ($null -ne $script:Contract.SmokeTest.PSObject.Properties['StabilitySeconds']) { [int]$script:Contract.SmokeTest.StabilitySeconds } else { 5 }
        $launchArgs = if ($null -ne $script:Contract.SmokeTest.PSObject.Properties['Arguments']) { [string]$script:Contract.SmokeTest.Arguments } else { '' }

        $startParams = @{ FilePath = $exePath; PassThru = $true }
        if (-not [string]::IsNullOrWhiteSpace($launchArgs)) {
            $startParams.ArgumentList = $launchArgs
        }

        $proc = Start-Process @startParams
        try {
            if ($stabilitySec -gt 0) {
                Start-Sleep -Seconds $stabilitySec
            }
            $proc.HasExited | Should -BeFalse -Because "application should remain running for at least ${stabilitySec}s"
        }
        finally {
            if (-not $proc.HasExited) {
                $null = $proc.CloseMainWindow()
                Start-Sleep -Seconds 2
                if (-not $proc.HasExited) {
                    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    It 'Recorded no Application Error (1000/1001/1026) crash events for the executable' -Skip:(-not $script:HasSmokeExecutable) {
        $exeName = [System.IO.Path]::GetFileName($script:Contract.SmokeTest.ExecutablePath)
        $crashEvents = @(Get-WinEvent -FilterHashtable @{
            LogName   = 'Application'
            Id        = @(1000, 1001, 1026)
            StartTime = $script:TestStartTime
        } -ErrorAction SilentlyContinue | Where-Object {
            $_.Message -match [regex]::Escape($exeName)
        })

        $crashEvents.Count | Should -Be 0 -Because "no crash events should reference '$exeName'"
    }

    It 'Responds cleanly to CLI verification command when configured' -Skip:(-not $script:HasSmokeCliCheck) {
        $cliArgs = @(Split-CommandArgument -RawArguments $script:Contract.SmokeTest.CliCheckArguments)
        $cliOut = (& $script:Contract.SmokeTest.ExecutablePath @cliArgs 2>&1) -join [Environment]::NewLine
        $LASTEXITCODE | Should -Be 0
        if ($null -ne $script:Contract.SmokeTest.PSObject.Properties['ExpectedCliOutputPattern'] -and -not [string]::IsNullOrWhiteSpace([string]$script:Contract.SmokeTest.ExpectedCliOutputPattern)) {
            $cliOut | Should -Match ([string]$script:Contract.SmokeTest.ExpectedCliOutputPattern)
        }
    }

    It 'Leaves expected config file readable by standard user when configured' -Skip:(-not $script:HasSmokeConfigFile) {
        Test-Path -LiteralPath $script:Contract.SmokeTest.ConfigFilePath -PathType Leaf | Should -BeTrue
        $content = Get-Content -LiteralPath $script:Contract.SmokeTest.ConfigFilePath -Raw
        $content | Should -Not -BeNullOrEmpty
    }
}
