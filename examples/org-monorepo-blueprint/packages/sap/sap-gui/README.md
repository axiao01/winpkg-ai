# SAP GUI 7.70 (Deprecated — Retiring)

> **Retirement Status:** Marked `status: deprecated` in `manifest.yaml` while endpoints migrate to SAP GUI 8.00 via MECM supersedence. Retain this folder (including its uninstall wrapper and detection script) until MECM telemetry confirms **zero active installs**, then relocate to `archive/sap/sap-gui/`.

## Package Metadata
- **Package ID:** `sap-gui`
- **Owner:** `@contoso/erp-app-owners` (enforced by root `CODEOWNERS`)
- **Targets:** `MECM` only
- **Pinned Framework:** `Contoso.Packaging@1.3.2` (intentionally pinned to an earlier SemVer release so shared framework updates to `1.4.0` never break this retiring package)

## Installer & Vendor Quirks (Kept Local in Layer 3)
- Runs corporate SAP Installation Server single-file installer (`NwSapSetup.exe /Silent /Package="Contoso_SAPGUI770"`).
- Deploys scrubbed `SAPUILandscape.xml` from local `config/` directory; SAP-specific XML merge logic stays inside this package folder so retiring the app deletes the workaround cleanly.

## Detection & Registry Tattoo
- **Native Check:** File version of `C:\Program Files (x86)\SAP\FrontEnd\SAPgui\saplogon.exe >= 7.70.11`
- **Custom Tattoo:** `HKLM:\SOFTWARE\Contoso\Packages\SAP-GUI-770` (`Version = 7.70.11`, `PackageRevision = 3`)

## Release Tag Convention
- Git tag format: `apps/sap/sap-gui/7.70.11-r3`
