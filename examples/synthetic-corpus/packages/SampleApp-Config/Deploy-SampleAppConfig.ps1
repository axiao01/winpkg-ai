<#
.SYNOPSIS
    Synthetic mock complex package (Tier-C-Complex) with drifted template, HKCU, service, and config.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Uninstall')]
    [string]$DeploymentType = 'Install'
)

. (Join-Path -Path $PSScriptRoot -ChildPath 'LegacyTemplate.ps1')

$AppName = 'SampleApp-Config'
$AppVersion = '3.1.0'
$TattooPath = 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp-Config'
$ApiHeader = 'Authorization: Bearer fake_token_9876543210abcdef'
$DbConnection = 'Server=appdb01.internal.corp;Database=SampleApp;User ID=svc_app;Password=FakeDbPass!99;'

if ($DeploymentType -eq 'Install') {
    Write-PkgLog -Message "Starting install of $AppName $AppVersion"
    $helperExe = Join-Path -Path $PSScriptRoot -ChildPath 'Files\helper.exe'
    $exitCode = Invoke-ExeInstall -FilePath $helperExe -Arguments '/quiet /norestart'
    if ($exitCode -eq 0 -or $exitCode -eq 3010) {
        Start-Process -FilePath 'msiexec.exe' -ArgumentList '/qn /norestart' -Wait
        Set-ItemProperty -Path 'HKCU:\Software\Contoso\SampleAppConfig' -Name 'FirstRunComplete' -Value 1
        Restart-Service -Name 'SampleAppConfigSvc' -ErrorAction SilentlyContinue
        Set-AppRegistryTattoo -Path $TattooPath -Version $AppVersion -PackageRevision '2.0'
    }
    exit $exitCode
}
else {
    Write-PkgLog -Message "Starting uninstall of $AppName $AppVersion"
    Remove-AppRegistryTattoo -Path $TattooPath
    exit 0
}
