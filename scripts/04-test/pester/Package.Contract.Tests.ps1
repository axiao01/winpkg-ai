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

BeforeAll {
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
        $script:AllowedExitCodes = @($script:Contract.AllowedExitCodes)
    }

    $script:TestStartTime = (Get-Date).AddMinutes(-1)
}

Describe 'Tier 1: Deployment Contract' {
    Context 'Post-Install Verification' -Skip:($Phase -ne 'PostInstall') {
        It 'Completed SYSTEM install with an allowed exit code (0 or 3010)' -Skip:($null -eq $script:SandboxResults -or $null -eq $script:SandboxResults.Install) {
            $script:AllowedExitCodes | Should -Contain ([int]$script:SandboxResults.Install.ExitCode)
        }

        It 'Installed all expected files and versions' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['ExpectedFiles'] -or @($script:Contract.ExpectedFiles).Count -eq 0) {
            foreach ($fileSpec in @($script:Contract.ExpectedFiles)) {
                Test-Path -LiteralPath $fileSpec.Path -PathType Leaf | Should -BeTrue -Because "expected file '$($fileSpec.Path)' must exist after install"
                if ($null -ne $fileSpec.PSObject.Properties['MinVersion'] -and -not [string]::IsNullOrWhiteSpace($fileSpec.MinVersion)) {
                    $verInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($fileSpec.Path)
                    $rawVer = if (-not [string]::IsNullOrWhiteSpace($verInfo.FileVersion)) { $verInfo.FileVersion } else { $verInfo.ProductVersion }
                    $cleanVer = ($rawVer -replace '[^0-9\.].*$', '').Trim('.')
                    ([version]$cleanVer -ge [version]$fileSpec.MinVersion) | Should -BeTrue -Because "file '$($fileSpec.Path)' version '$cleanVer' must be >= '$($fileSpec.MinVersion)'"
                }
            }
        }

        It 'Configured all expected Windows services' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['ExpectedServices'] -or @($script:Contract.ExpectedServices).Count -eq 0) {
            foreach ($svcSpec in @($script:Contract.ExpectedServices)) {
                $svc = Get-Service -Name $svcSpec.Name -ErrorAction SilentlyContinue
                $svc | Should -Not -BeNullOrEmpty -Because "service '$($svcSpec.Name)' must be registered"
                if ($null -ne $svcSpec.PSObject.Properties['Status'] -and -not [string]::IsNullOrWhiteSpace($svcSpec.Status)) {
                    $svc.Status.ToString() | Should -Be $svcSpec.Status
                }
            }
        }

        It 'Created all expected shortcuts' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['ExpectedShortcuts'] -or @($script:Contract.ExpectedShortcuts).Count -eq 0) {
            foreach ($lnk in @($script:Contract.ExpectedShortcuts)) {
                Test-Path -LiteralPath $lnk -PathType Leaf | Should -BeTrue -Because "shortcut '$lnk' must exist"
            }
        }

        It 'Wrote custom enterprise registry tattoo key and expected properties' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['RegistryTattoo'] -or $null -eq $script:Contract.RegistryTattoo) {
            $tattooPath = $script:Contract.RegistryTattoo.Path
            Test-Path -LiteralPath $tattooPath | Should -BeTrue -Because "registry tattoo '$tattooPath' must exist"
            $regObj = Get-ItemProperty -LiteralPath $tattooPath
            if ($null -ne $script:Contract.RegistryTattoo.PSObject.Properties['Properties']) {
                foreach ($prop in $script:Contract.RegistryTattoo.Properties.PSObject.Properties) {
                    $regObj.($prop.Name) | Should -Be $prop.Value
                }
            }
        }

        It 'Passed MECM/Intune detection script with non-empty STDOUT and exit code 0' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['DetectionScriptPath'] -or -not (Test-Path -LiteralPath $script:Contract.DetectionScriptPath)) {
            $stdout = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Contract.DetectionScriptPath) -join [Environment]::NewLine
            $LASTEXITCODE | Should -Be 0
            $stdout.Trim() | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Post-Uninstall Verification' -Skip:($Phase -ne 'PostUninstall') {
        It 'Completed SYSTEM uninstall with an allowed exit code (0 or 3010)' -Skip:($null -eq $script:SandboxResults -or $null -eq $script:SandboxResults.Uninstall) {
            $script:AllowedExitCodes | Should -Contain ([int]$script:SandboxResults.Uninstall.ExitCode)
        }

        It 'Removed primary application files' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['ExpectedFiles'] -or @($script:Contract.ExpectedFiles).Count -eq 0) {
            foreach ($fileSpec in @($script:Contract.ExpectedFiles)) {
                Test-Path -LiteralPath $fileSpec.Path | Should -BeFalse -Because "file '$($fileSpec.Path)' should be removed on uninstall"
            }
        }

        It 'Removed custom enterprise registry tattoo key' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['RegistryTattoo'] -or $null -eq $script:Contract.RegistryTattoo) {
            Test-Path -LiteralPath $script:Contract.RegistryTattoo.Path | Should -BeFalse
        }

        It 'Returns empty STDOUT from MECM/Intune detection script after uninstall' -Skip:($null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['DetectionScriptPath'] -or -not (Test-Path -LiteralPath $script:Contract.DetectionScriptPath)) {
            $stdout = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Contract.DetectionScriptPath) -join [Environment]::NewLine
            $LASTEXITCODE | Should -Be 0
            $stdout.Trim() | Should -BeNullOrEmpty
        }
    }
}

Describe 'Tier 2: Non-Admin Runtime Smoke' -Skip:($Phase -ne 'PostInstall' -or $null -eq $script:Contract -or $null -eq $script:Contract.PSObject.Properties['SmokeTest'] -or $null -eq $script:Contract.SmokeTest) {
    It 'Launches cleanly and stays stable without crashing' -Skip:([string]::IsNullOrWhiteSpace($script:Contract.SmokeTest.ExecutablePath)) {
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
            Start-Sleep -Seconds $stabilitySec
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

    It 'Recorded no Application Error (1000/1001/1026) crash events for the executable' -Skip:([string]::IsNullOrWhiteSpace($script:Contract.SmokeTest.ExecutablePath)) {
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

    It 'Responds cleanly to CLI verification command when configured' -Skip:([string]::IsNullOrWhiteSpace($script:Contract.SmokeTest.ExecutablePath) -or [string]::IsNullOrWhiteSpace($script:Contract.SmokeTest.CliCheckArguments)) {
        $cliOut = (& $script:Contract.SmokeTest.ExecutablePath $script:Contract.SmokeTest.CliCheckArguments 2>&1) -join [Environment]::NewLine
        $LASTEXITCODE | Should -Be 0
        if (-not [string]::IsNullOrWhiteSpace($script:Contract.SmokeTest.ExpectedCliOutputPattern)) {
            $cliOut | Should -Match $script:Contract.SmokeTest.ExpectedCliOutputPattern
        }
    }

    It 'Leaves expected config file readable by standard user when configured' -Skip:([string]::IsNullOrWhiteSpace($script:Contract.SmokeTest.ConfigFilePath)) {
        Test-Path -LiteralPath $script:Contract.SmokeTest.ConfigFilePath -PathType Leaf | Should -BeTrue
        $content = Get-Content -LiteralPath $script:Contract.SmokeTest.ConfigFilePath -Raw
        $content | Should -Not -BeNullOrEmpty
    }
}
