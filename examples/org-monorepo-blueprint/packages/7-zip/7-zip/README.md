# 7-Zip (x64)

Standard enterprise file archiver deployed silently to corporate Windows endpoints via **MECM** and **Microsoft Intune**.

## Package Metadata
- **Package ID:** `7-zip`
- **Owner:** `@contoso/endpoint-packaging`
- **Deployment Context:** `NT AUTHORITY\SYSTEM` (64-bit)
- **Pinned Framework:** `Contoso.Packaging@1.4.0` (bundling `PSAppDeployToolkit@4.0.5`)

## Installer & Silent Switches
- **Installer:** `7z2408-x64.msi` (fetched from internal artifact store and SHA-256 verified at CI build time)
- **Install:** `Start-ADTMsiProcess -Action Install -FilePath '7z2408-x64.msi' -ArgumentList 'ALLUSERS=1 /qn /norestart'`
- **Uninstall:** `Start-ADTMsiProcess -Action Uninstall -ProductCode '{23170F69-40C1-2702-2408-000001000000}'`

## Detection & Registry Tattoo
- **Native Check:** MSI ProductCode `{23170F69-40C1-2702-2408-000001000000}` with `DisplayVersion >= 24.08`
- **Custom Tattoo:** `HKLM:\SOFTWARE\Contoso\Packages\7-Zip` (`Version = 24.08`, `PackageRevision = 1`)

## Release Tag Convention
- Git tag format: `apps/7-zip/7-zip/24.08-r1`
