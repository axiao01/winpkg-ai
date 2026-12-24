<#
.SYNOPSIS
    Synthetic mock legacy enterprise packaging template (canonical reference copy).

.DESCRIPTION
    Simulates a bloated legacy packaging wrapper defining 14 functions:
      - 5 actively used core functions (Write-PkgLog, Invoke-MsiInstall, Invoke-ExeInstall,
        Set-AppRegistryTattoo, Remove-AppRegistryTattoo).
      - 9 realistic unused/dead legacy functions accumulated over a decade (Flash, IE,
        Silverlight, Windows 7, ActiveX, Java 6, Windows XP, boot.ini, Lotus Notes).
#>

function Write-PkgLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [Parameter(Mandatory = $false)][ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [Parameter(Mandatory = $false)][string]$LogPath = 'C:\Windows\Logs\Software\winpkg-demo.log'
    )
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Write-Verbose "[$stamp][$Level] $Message"
}

function Invoke-MsiInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MsiPath,
        [Parameter(Mandatory = $false)][string]$Arguments = 'ALLUSERS=1 /qn /norestart',
        [Parameter(Mandatory = $false)][string]$TransformPath,
        [Parameter(Mandatory = $false)][switch]$Uninstall
    )
    $actionFlag = if ($Uninstall) { '/x' } else { '/i' }
    $argString = "$actionFlag `"$MsiPath`" $Arguments"
    if (-not [string]::IsNullOrWhiteSpace($TransformPath)) {
        $argString += " TRANSFORMS=`"$TransformPath`""
    }
    Write-PkgLog -Message "Running msiexec.exe $argString"
    return 0
}

function Invoke-ExeInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string]$Arguments = '/S',
        [Parameter(Mandatory = $false)][int]$TimeoutSeconds = 900 # Local packager drift hotfix
    )
    Write-PkgLog -Message "Running EXE '$FilePath' with args '$Arguments' (timeout ${TimeoutSeconds}s)"
    return 0
}

function Set-AppRegistryTattoo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $false)][string]$PackageRevision = '1.0'
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $Path -Name 'Version' -Value $Version
    Set-ItemProperty -LiteralPath $Path -Name 'PackageRevision' -Value $PackageRevision
    Set-ItemProperty -LiteralPath $Path -Name 'InstallDate' -Value ((Get-Date).ToString('yyyy-MM-dd'))
}

function Remove-AppRegistryTattoo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

# --- Legacy / Dead Functions (0 callers in modern packages) ---

function Disable-FlashPlayerAutoUpdate {
    [CmdletBinding()]
    param()
    Write-PkgLog -Message 'Legacy Adobe Flash mms.cfg helper (deprecated).'
}

function Reset-InternetExplorerZones {
    [CmdletBinding()]
    param([string]$ZoneId = '2')
    Write-PkgLog -Message "Legacy IE Zone $ZoneId reset helper (deprecated)."
}

function Remove-SilverlightRuntime {
    [CmdletBinding()]
    param()
    Write-PkgLog -Message 'Legacy Microsoft Silverlight cleanup helper (deprecated).'
}

function Set-Win7TaskbarPin {
    [CmdletBinding()]
    param([string]$ShortcutPath)
    Write-PkgLog -Message "Legacy Windows 7 taskbar pin helper for '$ShortcutPath' (deprecated)."
}

function Invoke-LegacyActiveXRegister {
    [CmdletBinding()]
    param([string]$OcxPath)
    Write-PkgLog -Message "Legacy ActiveX regsvr32 helper for '$OcxPath' (deprecated)."
}

function Clear-Java6DeploymentCache {
    [CmdletBinding()]
    param()
    Write-PkgLog -Message 'Legacy Java 6 cache cleanup helper (deprecated).'
}

function Enable-WindowsXpCompatShim {
    [CmdletBinding()]
    param([string]$ExecutablePath)
    Write-PkgLog -Message "Legacy Windows XP compatibility shim helper for '$ExecutablePath' (deprecated)."
}

function Update-BootIniLegacySwitch {
    [CmdletBinding()]
    param([string]$SwitchName = '/3GB')
    Write-PkgLog -Message "Legacy boot.ini helper for '$SwitchName' (deprecated)."
}

function Backup-LotusNotesIni {
    [CmdletBinding()]
    param([string]$NotesIniPath = 'C:\Program Files\IBM\Lotus\Notes\notes.ini')
    Write-PkgLog -Message "Legacy Lotus Notes backup helper for '$NotesIniPath' (deprecated)."
}
