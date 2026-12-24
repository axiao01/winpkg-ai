# 06 — Git Repository & Versioning Strategy for Packaging Teams

Moving Windows application packaging off shared SMB folders (`\\sccm-source\Apps\App_v2_FINAL\`) into Git is one of the highest-leverage steps in modernizing an enterprise MECM / Intune practice—and the single biggest multiplier for GenAI coding agents.

This guide lays out the recommended repository topology, binary separation model, versioning scheme, and branching workflow for enterprise packaging teams.

---

## 1. Shared Packaging Repo: "Code in Git, Binaries in Artifact Storage"

**Yes—the packaging team should share a common Git repository** for all packaging source code:
- Thin app-specific install/uninstall wrapper scripts (`Deploy-Application.ps1`)
- Standardized MECM / Intune detection scripts (`Detect-Application.ps1`)
- Pester v5 contract configurations (`test-config.json`) and custom tests
- Lightweight enterprise config files (`.ini`, `.xml`, `.json`, `.reg` templates — scrubbed of secrets)
- CI/CD workflows, linters, and `winpkg-ai` agent skills (`agents/skills/`)

### Never Commit Binaries or Secrets to Git
- **No large payloads in Git**: Never commit `.msi`, `.exe`, `.cab`, `.wim`, `.zip`, `.iso`, `.msp`, `.mst`, or `.intunewin` files (avoid Git LFS for multi-GB vendor installers as well; it slows CI clones and bloats repository storage).
- **No secrets in Git**: Never commit license keys, service passwords, API tokens, or code-signing private keys. Inject runtime secrets via approved MECM/Intune/vault mechanisms.
- **Immutable binary artifact storage**: Store vetted, malware-scanned vendor installers in an immutable internal store (JFrog Artifactory, Sonatype Nexus, Azure Blob Storage, or a versioned read-only UNC staging share).
- **Manifest-driven assembly**: Each application folder includes a small `manifest.yaml` (or `package.json`) declaring the exact installer version, artifact URI/path, and **SHA-256 checksum**. On merge/release, CI/CD downloads the vetted binary, verifies its SHA-256 hash, signs the PowerShell scripts, and assembles the final MECM content source folder or `.intunewin` bundle.

---

## 2. Monorepo vs. 2-Repo Split (Framework vs. App Catalog)

Choose the topology that matches your team size and maturity—both keep all application packages together in one shared app catalog:

| Topology | Structure | Best Fit | Trade-offs |
| :--- | :--- | :--- | :--- |
| **Single Monorepo** | One repo with `/framework/` + `/packages/<vendor>/<app>/` + `/agents/` | Smaller teams (<5 packagers) or initial modernization rollout | Simplest CI setup and atomic changes across framework + apps; requires disciplined CODEOWNERS rules so app PRs cannot casually edit `/framework/` |
| **2-Repo Split (Recommended at Scale)** | **Repo 1 (`packaging-framework`)**: shared core module (PSADT v4 + company `.psm1` extension), SemVer-versioned (`v1.2.0`) and published to an internal PowerShellGet/NuGet feed.<br>**Repo 2 (`app-packages`)**: shared monorepo holding all apps' thin wrappers, detection scripts, tests, and manifests pinning `frameworkVersion`. | Medium-to-large teams (5+ packagers) or 100+ managed applications | Clean separation of blast radius: updating the core framework to `v1.3.0` **never silently breaks** untested apps still pinned to `v1.2.0`; apps upgrade their pinned `frameworkVersion` deliberately when updated |

> **Why not one Git repo per application?** Creating 500 separate repositories creates massive overhead for CI workflow updates, agent skill distribution, cross-estate AST audits, and template migrations. Keep all apps in one shared `app-packages` catalog.

---

## 3. App Versioning Without Folder Sprawl

Eliminate legacy folder sprawl (`7Zip_23.01/`, `7Zip_24.08/`, `7Zip_24.08_FIX2_FINAL/`) inside Git:

1. **One canonical folder per app in Git**: Always edit `packages/<vendor>/<app>/` in place.
2. **Git commits + namespaced release tags for history & rollback**:
   - Tag every released build using the format `apps/<app>/<vendorVersion>-r<pkgRev>` (for example, `apps/7zip/24.08-r1`, then `apps/7zip/24.08-r2` if you revise silent flags or enterprise config without a vendor version bump).
   - Rollbacks or hotfixes on an older release are simply a branch from that tag.
3. **Immutable versioned output folders on the MECM / Intune staging side**:
   - While Git keeps a single clean `packages/7-zip/7-zip/` folder, CI/CD publishes each tagged build to an immutable, versioned output directory on the MECM content share (e.g., `\\sccm-source\Apps\7-Zip\24.08-r1\` and `\\sccm-source\Apps\7-Zip\24.08-r2\`) or uploads a versioned `.intunewin` to Intune.
   - This gives MECM/Intune full **N and N-1 side-by-side deployment and supersedence** with zero folder clutter in Git.

---

## 4. Branching, PR Reviews & GenAI Agent Synergy

### Standard Trunk-Based Packaging Workflow
1. Create a short-lived feature branch per package change: `pkg/<app>-<version>-r<rev>` (e.g., `pkg/7zip-24.08-r1`).
2. Author or update the thin wrapper, `manifest.yaml`, detection script, and `test-config.json`.
3. Open a Pull Request against `main`:
   - **Automated PR checks**: PowerShell AST syntax validation (`5.1` & `7+`), secret scan (`Invoke-SecretScrub.ps1`), manifest schema & SHA-256 verification, and Tier 1 / Tier 2 Windows Sandbox verification (`Invoke-SandboxTest.ps1`).
   - **Human review**: Peer packager approves silent switches, registry tattooing, and detection logic; `CODEOWNERS` protects shared framework files and CI pipelines.
4. Merge to `main` -> tag `apps/<app>/<vendorVersion>-r<pkgRev>` -> release CI assembles vetted binaries, applies Authenticode code signing, and stages to **MECM Pilot / Intune Ring 0**.

### Why a Shared Git Repo Supercharges GenAI Agents
- **Single source of truth for skills & golden examples**: AI coding agents (`app-packager`, `test-debugger`) read one canonical copy of `agents/skills/`, the compact Template API Cheat Sheet, and nearby golden packages instead of guessing conventions from drifting SMB folders.
- **Tiny, reviewable diffs**: Instead of copying a 10,000-line template into a new UNC directory, an agent PR touches ~50–150 lines across `Deploy-Application.ps1`, `Detect-Application.ps1`, `manifest.yaml`, and `test-config.json`.
- **Reproducible verification**: Every AI-authored change triggers the exact same deterministic CI and Sandbox checks as a human packager's PR.

---

## 5. Concrete Folder Tree & `manifest.yaml` Example

### Recommended `app-packages` Repository Layout

```text
app-packages/
├── .github/
│   └── workflows/
│       ├── pr-validate.yml          # AST syntax, secret scan, manifest check, Sandbox test
│       └── release-stage.yml        # Fetch vetted binary, verify SHA-256, sign, stage MECM/Intune
├── CODEOWNERS                       # Protects CI workflows, skills, and shared configs
├── agents/
│   ├── skills/                      # Shared winpkg-ai skills (app-packager, test-debugger)
│   └── template-api-cheatsheet.md   # Compact 1-2 page framework reference
├── docs/
│   └── packaging-standards.md
└── packages/
    ├── 7-zip/
    │   └── 7-zip/
    │       ├── manifest.yaml        # Pins frameworkVersion, binary source, and SHA-256
    │       ├── Deploy-Application.ps1
    │       ├── Detect-Application.ps1
    │       ├── test-config.json     # Tier 1 / Tier 2 Pester contract config
    │       └── config/              # Optional small non-secret config files (.ini/.xml/.json)
    └── contoso/
        └── sample-app/
            ├── manifest.yaml
            ├── Deploy-Application.ps1
            ├── Detect-Application.ps1
            └── test-config.json
```

### Example `packages/7-zip/7-zip/manifest.yaml`

```yaml
schemaVersion: "1.0"
package:
  id: "7-zip"
  vendor: "7-Zip"
  displayName: "7-Zip 24.08 (x64)"
  vendorVersion: "24.08"
  packageRevision: 1
  architecture: "x64"
  ownerTeam: "endpoint-packaging"

framework:
  name: "Contoso.PackagingFramework"   # Or PSAppDeployToolkit v4
  version: "1.2.0"                     # Pinned SemVer — never breaks silently

installers:
  - fileName: "7z2408-x64.msi"
    type: "MSI"
    artifactUri: "https://artifacts.corp.example/winpkg/7-zip/24.08/7z2408-x64.msi"
    sha256: "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"
    productCode: "{23170F69-40C1-2702-2408-000001000000}"

deployment:
  context: "System"
  installCommand: "powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\\Deploy-Application.ps1 -DeploymentType Install"
  uninstallCommand: "powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\\Deploy-Application.ps1 -DeploymentType Uninstall"
  allowedExitCodes: [0, 3010]
  detectionScript: "Detect-Application.ps1"
  registryTattooPath: "HKLM:\\SOFTWARE\\Contoso\\Packages\\7-Zip"

testing:
  contractConfig: "test-config.json"
  tier: "Tier-2"                       # Tier-1 (SYSTEM contract) + Tier-2 (Non-admin smoke)
```
