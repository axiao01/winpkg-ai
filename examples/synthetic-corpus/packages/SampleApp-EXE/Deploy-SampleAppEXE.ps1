<#
.SYNOPSIS
    Synthetic mock EXE package (Tier-B-Moderate) with custom registry write and fake secrets.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Uninstall')]
    [string]$DeploymentType = 'Install'
)

. (Join-Path -Path $PSScriptRoot -ChildPath '..\..\LegacyTemplate.ps1')

$AppName = 'SampleApp-EXE'
$AppVersion = '1.8.2'
$TattooPath = 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp-EXE'
$ServicePassword = 'DummyPass123!'
$LegacyMirror = '\\fileserver01.corp.local\PkgShare\SampleApp'
$FallbackServerIp = '10.24.8.15'

if ($DeploymentType -eq 'Install') {
    Write-PkgLog -Message "Starting install of $AppName $AppVersion (mirror: $LegacyMirror, ip: $FallbackServerIp)"
    $exeFile = Join-Path -Path $PSScriptRoot -ChildPath 'Files\installer.exe'
    $exitCode = Invoke-ExeInstall -FilePath $exeFile -Arguments "/VERYSILENT /NORESTART /SVC_PASS=$ServicePassword"
    if ($exitCode -eq 0 -or $exitCode -eq 3010) {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Contoso\SampleApp-EXE' -Name 'AutoUpdate' -Value 0
        Set-AppRegistryTattoo -Path $TattooPath -Version $AppVersion -PackageRevision '1.1'
    }
    exit $exitCode
}
else {
    Write-PkgLog -Message "Starting uninstall of $AppName $AppVersion"
    $exitCode = Invoke-ExeInstall -FilePath 'C:\Program Files\SampleApp-EXE\unins000.exe' -Arguments '/VERYSILENT /NORESTART'
    Remove-AppRegistryTattoo -Path $TattooPath
    exit $exitCode
}
