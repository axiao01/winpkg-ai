# 06 — Git Repository, Enterprise Org Layout & Versioning Strategy

Moving Windows application packaging off shared SMB folders (`\\sccm-source\Apps\App_v2_FINAL\`) into Git is one of the highest-leverage steps in modernizing an enterprise MECM / Intune practice—and the single biggest multiplier for GenAI coding agents.

This guide defines the recommended **enterprise GitHub organization layout**, **per-app catalog presentation**, **binary separation model**, **versioning & retirement lifecycle**, and **trunk-based PR workflow** for packaging teams operating at scale (50 to 500+ applications).

---

## 1. Enterprise GitHub Org Layout (2–3 Repo Model)

A common architectural question when moving to Git is whether to create **one Git repository per application** or **one shared repository for vendor packages**. At enterprise scale, **one shared vendor-app monorepo decisively beats 1-repo-per-app**.

### Recommended 2–3 Repository Organization Topology

| Repository | Scope & Contents | Versioning / Access Model | Best Fit & Rationale |
| :--- | :--- | :--- | :--- |
| **`<org>/packaging-framework`** | Shared **PSADT v4** base + thin internal company extension module (e.g., `Contoso.Packaging.psm1`), unit tests, and reusable build actions | **SemVer tagged** (`v1.4.0`), published to an internal PowerShellGet / NuGet feed (or pinned Git release) | Separates platform blast radius from daily app packaging; upgrading the framework never silently breaks pinned apps (see [03 — 3-Layer Shared Library Strategy](03-template-modernization.md#shared-library-abstraction-strategy-3-layer-split)) |
| **`<org>/vendor-app-packages`** | All standard third-party & vendor applications under `packages/<vendor>/<app>/`, auto-generated root `CATALOG.md`, `CODEOWNERS`, CI workflows, and shared `winpkg-ai` agent skills | **Namespaced per-app Git tags** (`apps/<vendor>/<app>/<version>-r<rev>`); standard packaging-team read/write with `CODEOWNERS` review gates | Single browsable source of truth for 50–500+ vendor apps; eliminates 500x CI boilerplate, keeps AI skills and golden examples unified, and enables instant cross-estate AST audits |
| **`<org>/restricted-app-packages`** *(Optional)* | Regulated, M&A, trading-desk, or defense/ITAR vendor/LOB packages requiring strict read isolation | Same layout and CI workflows as `vendor-app-packages`, with restricted GitHub repository read permissions | Split out **only** when GitHub repo-level **read-permission isolation** is a hard compliance requirement—never split by department or app count alone |
| **Dev teams' own repos** *(In-house apps)* | Internally developed line-of-business applications and their MSI/MSIX build pipelines | Owned and versioned alongside the application source code | In-house apps stay with their respective engineering teams instead of being copied into the endpoint packaging team's vendor catalog |

> **Why not 1 Git repo per application?** Creating 500 separate repositories turns every CI workflow improvement, PSScriptAnalyzer policy update, `winpkg-ai` agent skill revision, or estate-wide AST audit into 500 Pull Requests. Keeping all standard vendor packages in `<org>/vendor-app-packages` gives you one CI pipeline, one live `CATALOG.md`, and one place for engineers and AI agents to inspect working golden examples.

### How One Shared Repo Scales Cleanly to 500+ Applications

Four concrete guardrails keep `<org>/vendor-app-packages` fast, uncluttered, and safe even with hundreds of managed applications:

1. **Path-filtered CI (only build and test what changed):**
   - Pull Request workflows inspect `git diff --name-only` (or a path-filter action) and run manifest validation, secret scanning, and Windows Sandbox verification **only** for the modified `packages/<vendor>/<app>/` folders—never rebuilding all 500 apps on every PR.
2. **Per-vendor / per-team `CODEOWNERS`:**
   - Root `CODEOWNERS` protects `.github/`, `agents/`, and `CATALOG.md` under platform leads while automatically routing vendor folders to domain owners (for example, `/packages/sap/ @contoso/erp-app-owners`, `/packages/adobe/ @contoso/workplace-apps`).
3. **External immutable binary artifact storage referenced by SHA-256:**
   - Never commit `.msi`, `.exe`, `.cab`, `.wim`, `.zip`, `.iso`, `.msp`, `.mst`, or `.intunewin` files to Git (and avoid Git LFS for multi-GB vendor installers—it slows CI clones and inflates storage).
   - Store vetted, malware-scanned binaries in an immutable internal artifact store (JFrog Artifactory, Sonatype Nexus, Azure Blob Storage, or a versioned read-only UNC staging share) and reference them by **URI + SHA-256 checksum** in `manifest.yaml`.
   - Never commit license keys, service passwords, API tokens, or code-signing keys to Git; inject runtime secrets through approved MECM/Intune/vault mechanisms.
4. **Namespaced Git release tags (zero folder sprawl):**
   - Edit `packages/<vendor>/<app>/` in place instead of creating `7Zip_23.01/`, `7Zip_24.08/`, `7Zip_24.08_FIX2_FINAL/`.
   - Tag every released build using `apps/<vendor>/<app>/<version>-r<rev>` (or `apps/<app>/<version>-r<rev>` when IDs are globally unique), such as `apps/7-zip/7-zip/24.08-r1` followed by `apps/7-zip/7-zip/24.08-r2` when revising silent flags or config without a vendor version bump.
   - CI/CD publishes each tagged build to an immutable, versioned MECM content folder (`\\sccm-source\Apps\7-Zip\24.08-r1\`, `24.08-r2\`) or versioned Intune `.intunewin`, giving full **N and N-1 side-by-side supersedence and rollback** with zero clutter in Git.

---

## 2. How to Show Each App Inside the Monorepo

When 300+ apps live in one repository, discoverability matters as much as automation. Make Git itself the live, self-updating application catalog.

### Auto-Generated Root `CATALOG.md` (Git as the Live Catalog)

Instead of maintaining a stale Wiki or Excel tracker, run `scripts/05-stage/New-PackageCatalog.ps1` in CI to rebuild a root `CATALOG.md` directly from every `packages/<vendor>/<app>/manifest.yaml` file:

```powershell
.\scripts\05-stage\New-PackageCatalog.ps1 `
    -PackagesRoot .\packages `
    -OutputPath .\CATALOG.md
```

The generated `CATALOG.md` opens with a summary table (**Total Applications**, **Active vs. Deprecated**, **MECM / Intune / Dual-Platform Coverage**) followed by a sorted, clickable table linking directly to each app's folder:

| App | Vendor | Version (Rev) | Targets | Framework | Owner | Status |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| [7-Zip](../examples/org-monorepo-blueprint/packages/7-zip/7-zip/) | 7-Zip | `24.08` (r1) | MECM, Intune | `Contoso.Packaging@1.4.0` | `@contoso/endpoint-packaging` | Active |
| [Adobe Acrobat Reader](../examples/org-monorepo-blueprint/packages/adobe/acrobat-reader/) | Adobe | `24.005.20320` (r2) | MECM, Intune | `Contoso.Packaging@1.4.0` | `@contoso/workplace-apps` | Active |
| [SAP GUI 7.70](../examples/org-monorepo-blueprint/packages/sap/sap-gui/) | SAP | `7.70.11` (r3) | MECM | `Contoso.Packaging@1.3.2` | `@contoso/erp-app-owners` | Deprecated |

See the complete, copy-paste-ready mini repository in [examples/org-monorepo-blueprint/](../examples/org-monorepo-blueprint/).

### Standard 6-File Per-App Folder Layout

Every package under `packages/<vendor>/<app>/` follows the exact same minimal footprint so both humans and AI agents know where every file lives:

```text
vendor-app-packages/
├── .github/
│   └── workflows/
│       ├── pr-validate.yml              # Path-filtered AST, secret scan, manifest check, Sandbox test
│       ├── update-catalog.yml           # Runs New-PackageCatalog.ps1 to keep CATALOG.md current
│       └── release-stage.yml            # Fetch binary, verify SHA-256, bundle framework, sign, stage
├── CATALOG.md                           # Auto-generated live catalog (never hand-edited)
├── CODEOWNERS                           # Protects CI/agents and routes per-vendor PR approvals
├── agents/
│   ├── skills/                          # Shared winpkg-ai skills (app-packager, test-debugger)
│   └── template-api-cheatsheet.md       # Compact 1-2 page framework reference
└── packages/
    └── <vendor>/
        └── <app>/
            ├── manifest.yaml            # 1. Machine-readable App Identity Card & framework pin
            ├── README.md                # 2. Human runbook: switches, vendor quirks, owner notes
            ├── Invoke-AppDeployToolkit.ps1  # 3. Thin per-app PSADT v4 wrapper (~50-120 lines)
            ├── Detect-Application.ps1   # 4. Standardized MECM/Intune detection script
            ├── test-config.json         # 5. Tier 1 / Tier 2 Pester v5 contract config
            └── config/                  # 6. Optional small secret-scrubbed configs (.ini/.xml/.json)
```

### Complete `manifest.yaml` ("App Identity Card")

`manifest.yaml` is the single source of truth read by CI build pipelines, `New-PackageCatalog.ps1`, and packaging agents:

```yaml
schemaVersion: "1.0"
id: "7-zip"
vendor: "7-Zip"
name: "7-Zip"
version: "24.08"
packageRevision: 1
status: "active"                           # active | pilot | deprecated
owner: "@contoso/endpoint-packaging"
targets:
  - "MECM"
  - "Intune"

framework:
  name: "Contoso.Packaging"                # Layer 2 internal module (wraps PSADT v4)
  version: "1.4.0"                         # Pinned SemVer — CI bundles this exact version
  psadtVersion: "4.0.5"                    # Layer 1 PSADT v4 base engine version

artifacts:
  - fileName: "7z2408-x64.msi"
    type: "MSI"
    uri: "https://artifacts.corp.example/winpkg/7-zip/24.08/7z2408-x64.msi"
    sha256: "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"
    productCode: "{23170F69-40C1-2702-2408-000001000000}"

registryTattoo:
  path: "HKLM:\\SOFTWARE\\Contoso\\Packages\\7-Zip"
  versionValue: "Version"
  revisionValue: "PackageRevision"
```

### Handling Real-World Edge Cases

1. **Side-by-side major versions & distinct editions:**
   - Create separate canonical folders **only** when two versions or editions legitimately coexist on the same endpoint or target distinct user populations:
     - Major runtimes installed side by side: `packages/python/python-3.11/` alongside `packages/python/python-3.12/`
     - Distinct product editions: `packages/adobe/acrobat-reader/` alongside `packages/adobe/acrobat-pro/`
   - **Never** create versioned folders for routine in-place upgrades (`7-zip-24.07/` vs. `7-zip-24.08/`); update `packages/7-zip/7-zip/` in place and advance the Git tag.
2. **Safe application retirement (`deprecated` -> `archive/`):**
   - **Step 1 — Deprecate in place:** Set `status: "deprecated"` in `manifest.yaml`. CI immediately surfaces the app in `CATALOG.md`'s deprecated summary so no team adds new deployments.
   - **Step 2 — Drain endpoints:** Keep `Invoke-AppDeployToolkit.ps1` (uninstall logic) and `Detect-Application.ps1` intact inside `packages/<vendor>/<app>/` while MECM/Intune uninstall or supersedence deployments remove the app across the fleet.
   - **Step 3 — Archive only after cleanup:** Move `packages/<vendor>/<app>/` to `archive/<vendor>/<app>/` (outside `packages/` so active CI and `CATALOG.md` exclude it) **only after** endpoint compliance telemetry confirms zero active managed installs.

---

## 3. Branching, PR Reviews & GenAI Agent Synergy

### Standard Trunk-Based Packaging Workflow
1. Create a short-lived feature branch per package change: `pkg/<app>-<version>-r<rev>` (e.g., `pkg/7zip-24.08-r1`).
2. Author or update the thin `Invoke-AppDeployToolkit.ps1` wrapper, `manifest.yaml`, `README.md`, `Detect-Application.ps1`, and `test-config.json`.
3. Open a Pull Request against `main`:
   - **Path-filtered automated PR checks**: PowerShell AST syntax validation (`5.1` & `7+`), `PSScriptAnalyzer`, secret scan (`Invoke-SecretScrub.ps1`), manifest schema & SHA-256 verification, and Tier 1 / Tier 2 Windows Sandbox verification (`Invoke-SandboxTest.ps1`).
   - **Human review**: Peer packager + `CODEOWNERS` approve silent switches, registry tattooing, and detection logic.
4. Merge to `main` -> CI refreshes `CATALOG.md` -> tag `apps/<vendor>/<app>/<version>-r<rev>` -> release CI fetches vetted binaries, verifies SHA-256 hashes, **bundles the pinned PSADT v4 + internal extension module into the package**, applies Authenticode code signing, and stages to **MECM Pilot / Intune Ring 0**.

### Why a Shared Git Repo Supercharges GenAI Agents
- **Single source of truth for skills & golden examples**: AI coding agents (`app-packager`, `test-debugger`) read one canonical copy of `agents/skills/`, the compact Template API Cheat Sheet, and nearby golden packages instead of guessing conventions from drifting SMB folders.
- **Tiny, reviewable diffs**: Instead of copying a 10,000-line template into a new UNC directory, an agent PR touches ~50–150 lines across `Invoke-AppDeployToolkit.ps1`, `Detect-Application.ps1`, `manifest.yaml`, and `test-config.json`.
- **Reproducible verification**: Every AI-authored change triggers the exact same deterministic CI and Sandbox checks as a human packager's PR.

---

## Related Guides

- See [03 — Template Modernization & 3-Layer Shared Library Strategy](03-template-modernization.md#shared-library-abstraction-strategy-3-layer-split) for how to split `<org>/packaging-framework` cleanly across PSADT v4, a thin internal `.psm1` module, and per-app wrappers (plus the Rule of 3 and build-time bundling rules).
- See [examples/org-monorepo-blueprint/](../examples/org-monorepo-blueprint/) for a runnable 3-app blueprint with `CODEOWNERS`, `manifest.yaml` files, and an auto-generated `CATALOG.md`.
