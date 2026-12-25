# 05 — Security, Supply Chain & Enterprise Governance

Deploying software as `NT AUTHORITY\SYSTEM` across thousands of enterprise endpoints is a **Tier-0 privileged operation**. Adopting GenAI coding agents for packaging must *strengthen* security and auditability—never weaken it.

This document defines the five mandatory governance controls for running `winpkg-ai` in production.

---

## 1. Local Secret Redaction & Data Boundary

Before any packaging script or configuration file is exposed to an AI agent (especially cloud-hosted models):

1. **Extract text only**: Run `scripts/01-extract/Export-PackageCorpus.ps1` so binaries never leave your internal file share.
2. **Scrub locally**: Run `scripts/02-scrub/Invoke-SecretScrub.ps1 -RedactInternalHosts` on an internal workstation or runner.
   - Replaces multi-line PEM private keys, license/product keys, hardcoded passwords, `ConvertTo-SecureString -AsPlainText` secrets, API/SAS tokens, Basic/Bearer Authorization headers, JWTs, and database connection string passwords with syntax-safe deterministic placeholders (`REDACTED_PASSWORD`, `REDACTED_LICENSE_KEY`, `REDACTED_PRIVATE_KEY`, etc.).
   - Preserves PowerShell syntax and legitimate MSI ProductCode GUIDs so downstream AST analysis still works accurately.
   - Optionally redacts internal UNC paths (`\\server\share`), private FQDNs (`*.corp`, `*.local`, `*.internal`), and RFC1918 IPv4 addresses.
3. **Zero-leak reporting**: `redaction-report.json` and `redaction-report.md` record only file paths, line numbers, and matched rule names—never raw secret values.
4. **Secret injection at runtime**: Never bake real secrets back into committed Git scripts. Inject license keys or service tokens via approved enterprise mechanisms (MECM task sequence / deployment variables, Intune OMA-URI/remediation policies, enterprise KMS/license servers, or protected vaults).

---

## 2. Vetted Binary Supply Chain

AI agents must **never** download executables or installers from arbitrary internet URLs during packaging.

- **Approved intake only**: Vendor installers must enter through your organization's existing software intake / vulnerability scanning workflow (malware scan, vendor Authenticode signature verification, SHA-256 hash recording).
- **Hash pinning**: Record the SHA-256 hash of every vetted binary in the package manifest / `inventory.csv` and verify it in CI before bundling `.intunewin` or staging to MECM content shares.
- **Metadata-only inspection for AI**: When an AI agent needs installer details (ProductCode, UpgradeCode, ProductVersion, silent switches), extract that metadata locally (e.g., via `WindowsInstaller.Installer` COM or vendor documentation) rather than uploading the binary.

---

## 3. Pull Request & Automated Quality Gates

Treat every AI-authored or AI-modified package as untrusted code until it passes automated and human gates:

| Gate | Enforcement | Blocks Merge? |
| :--- | :--- | :--- |
| **PowerShell AST Syntax Check** | `Parser::ParseFile` across all `.ps1`/`.psm1` | Yes |
| **Secret Scan Gate** | `Invoke-SecretScrub.ps1` / enterprise secret scanner asserts 0 new unredacted findings | Yes |
| **Frozen Legacy Core Check** | CI rule ensuring package PRs do not alter shared legacy template core files | Yes |
| **Tier 1 & Tier 2 Sandbox Verification** | Attached passing `sandbox-results.json` (install as `SYSTEM`, detection pass, non-admin smoke pass, clean uninstall) | Yes |
| **Human Packager Code Review** | At least 1 endpoint engineer approves diff, silent switches, registry paths, and detection logic | Yes |

---

## 4. Authenticode Code Signing

All PowerShell deployment and detection scripts deployed to endpoints should run under `AllSigned` (or constrained enterprise signing policies):

- **Never give AI agents access to code-signing certificates or private keys.**
- Perform Authenticode signing strictly inside a hardened CI/CD release pipeline (using an HSM, Azure Trusted Signing, or enterprise PKI service principal) **after** PR approval and merge to `main`.
- Always include an RFC 3161 trusted timestamp server (`-TimestampServer`) so signatures remain valid after certificate expiration.
- Sign both the deployment script(s) **and** the generated MECM/Intune detection script (`Detect-<App>.ps1`).

---

## 5. Staged MECM Pilot & Intune Ring Promotion

No package—human-authored or AI-assisted—goes straight to all endpoints.

```mermaid
flowchart LR
    M["Merged & Signed Artifact"] --> R0["Ring 0 / MECM Pilot\n(IT & Packaging Team)\n5–20 Devices"]
    R0 -->|"Human Sign-Off\n100% Install + 0 Crashes"| R1["Ring 1 / Early Adopters\n(Volunteer Cohort)\n50–200 Devices"]
    R1 -->|"24–72h Soak\n>=98% Success"| R2["Ring 2 / Broad Production\n(Phased Waves)"]
```

### Mandatory Promotion Criteria
1. **Ring 0 (Pilot Collection / IT Test Group)**:
   - Explicit human approval required to stage and deploy.
   - Verify real-world MECM/Intune compliance reporting, Software Center / Company Portal UX, detection accuracy, and uninstall workflow on real corporate-imaged endpoints (with enterprise EDR/AV active).
2. **Ring 1 (Early Adopters)**:
   - Monitor MECM deployment status / Intune device install status and Windows Error Reporting telemetry for 24–72 hours.
   - Define an explicit rollback trigger (e.g., >2% install failure rate or >1 confirmed helpdesk crash incident pauses rollout).
3. **Ring 2 (Broad Production)**:
   - Roll out in phased waves with maintenance windows respected for apps returning `3010` (reboot required).
