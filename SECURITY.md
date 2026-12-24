# Security Policy

## Enterprise Operational Safety Rules

`winpkg-ai` is built for enterprise endpoint packaging teams operating under strict security and compliance controls. Every adopter and contributor must enforce the following non-negotiable guardrails:

### 1. Never Upload Installer Binaries to LLM Providers
- Always run `scripts/01-extract/Export-PackageCorpus.ps1` locally to isolate lightweight scripts and configuration files from installer payloads (`.msi`, `.exe`, `.cab`, `.zip`, `.wim`, `.msp`, `.mst`, `.iso`, etc.).
- Keep vendor installers on vetted internal storage or artifact feeds. Only share extracted metadata (file names, sizes, MSI property summaries) with AI coding agents.

### 2. Always Scrub Secrets Locally Before AI Analysis
- Run `scripts/02-scrub/Invoke-SecretScrub.ps1` (with `-RedactInternalHosts` when using external/cloud LLM endpoints) on your extracted corpus **before** granting any AI agent read access.
- Review `redaction-report.md` and `redaction-report.json` to verify sensitive material was caught. By design, redaction reports record only file paths, line numbers, and matched rule names—never the raw secret values.
- Perform a manual spot-check on high-risk config files (`.ini`, `.xml`, `.json`, `.cmd`) for custom proprietary credential formats.

### 3. Untrusted Package Execution Belongs in Ephemeral Isolation
- Never run unverified AI-generated install or uninstall scripts directly on a corporate workstation or shared build server.
- Execute packaging tests inside disposable, network-isolated environments (Windows Sandbox via `scripts/04-test/Invoke-SandboxTest.ps1`, Hyper-V checkpoints, or ephemeral CI VMs).

### 4. Authenticode Signing & Human Pilot-Ring Approval Gates
- Treat AI-generated packaging scripts identically to untrusted developer PRs: require human code review and automated Tier 1/2 sandbox verification before merging.
- Sign all production deployment and detection scripts with your enterprise Authenticode code-signing certificate in a locked-down CI/CD signing step—never expose signing keys to an AI agent.
- Promote signed packages through staged rings (MECM Pilot collection / Intune Ring 0 -> Early Adopters -> Broad Production) with explicit human approval gates between rings.

## Reporting a Vulnerability in `winpkg-ai`

If you discover a security vulnerability in `winpkg-ai` (such as a secret-redaction bypass, unsafe command execution in a harness script, or injection flaw):

1. **Do not** open a public GitHub issue with exploit details.
2. Use GitHub's **Private Vulnerability Reporting** ("Report a vulnerability" under the repository's **Security** tab), or contact the maintainers directly via the repository owner's GitHub profile.
3. Include a clear description, reproduction steps, affected script(s), and suggested remediation if available.

We aim to acknowledge reports within 3 business days and coordinate a fix before public disclosure.
