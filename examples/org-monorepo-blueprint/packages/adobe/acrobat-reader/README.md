# Adobe Acrobat Reader (64-bit MUI)

Enterprise PDF reader package with corporate Adobe Customization Wizard transform (`.mst`) disabling automatic cloud sign-in prompts and vendor self-updater.

> **Edition Naming Note:** Separate editions live in distinct folders (`packages/adobe/acrobat-reader/` vs. `packages/adobe/acrobat-pro/`), whereas in-place version upgrades edit `acrobat-reader/` in place and advance the Git release tag.

## Package Metadata
- **Package ID:** `acrobat-reader`
- **Owner:** `@contoso/workplace-apps`
- **Deployment Context:** `NT AUTHORITY\SYSTEM` (64-bit)
- **Pinned Framework:** `Contoso.Packaging@1.4.0` (bundling `PSAppDeployToolkit@4.0.5`)

## Installer & Vendor Quirks (Kept Local in Layer 3)
- Closes running `Acrobat` / `AcroRd32` processes via PSADT `Close-ADTSession` / `Show-ADTInstallationWelcome`.
- Applies `Contoso-AcroRdrDC.mst` (`TRANSFORMS="Contoso-AcroRdrDC.mst" EULA_ACCEPT=YES UPDATE_MODE=0`).
- Revision `r2` disables the Adobe ARM scheduled task inside this package's own `Invoke-AppDeployToolkit.ps1` wrapper (kept app-local per the Rule of 3, never pushed into `Contoso.Packaging.psm1`).

## Detection & Registry Tattoo
- **Native Check:** MSI ProductCode `{AC76BA86-7AD7-FFFF-7B44-AC0F074E4100}` with `DisplayVersion >= 24.005.20320`
- **Custom Tattoo:** `HKLM:\SOFTWARE\Contoso\Packages\Adobe-Acrobat-Reader` (`Version = 24.005.20320`, `PackageRevision = 2`)

## Release Tag Convention
- Git tag format: `apps/adobe/acrobat-reader/24.005.20320-r2`
