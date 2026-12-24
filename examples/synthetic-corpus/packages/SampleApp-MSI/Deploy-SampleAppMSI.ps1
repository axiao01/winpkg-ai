<#
.SYNOPSIS
    Synthetic mock MSI package (Tier-A-Simple) using the canonical LegacyTemplate.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Uninstall')]
    [string]$DeploymentType = 'Install'
)

. (Join-Path -Path $PSScriptRoot -ChildPath 'LegacyTemplate.ps1')

$AppName = 'SampleApp-MSI'
$AppVersion = '2.4.0'
$ProductCode = '{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}'
$LicenseKey = 'FAKE-1234-5678-9012'
$TattooPath = 'HKLM:\SOFTWARE\Contoso\Packages\SampleApp-MSI'

if ($DeploymentType -eq 'Install') {
    Write-PkgLog -Message "Starting install of $AppName $AppVersion"
    $msiFile = Join-Path -Path $PSScriptRoot -ChildPath 'Files\setup.msi'
    $mstFile = Join-Path -Path $PSScriptRoot -ChildPath 'Files\transform.mst'
    $exitCode = Invoke-MsiInstall -MsiPath $msiFile -TransformPath $mstFile -Arguments "ALLUSERS=1 PIDKEY=$LicenseKey /qn /norestart"
    if ($exitCode -eq 0 -or $exitCode -eq 3010) {
        Set-AppRegistryTattoo -Path $TattooPath -Version $AppVersion -PackageRevision '1.0'
    }
    exit $exitCode
}
else {
    Write-PkgLog -Message "Starting uninstall of $AppName $AppVersion"
    $exitCode = Invoke-MsiInstall -MsiPath $ProductCode -Uninstall -Arguments '/qn /norestart'
    Remove-AppRegistryTattoo -Path $TattooPath
    exit $exitCode
}
