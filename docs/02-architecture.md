# 02 — Pipeline Architecture & Artifact Contracts

`winpkg-ai` separates **deterministic local PowerShell processing** from **AI agent reasoning** using explicit, versionable file artifacts at every stage boundary. This keeps LLM context windows small, prevents secret or binary leakage, and makes every stage independently testable and auditable.

---

## End-to-End Data Flow

```mermaid
flowchart TD
    subgraph Local["Local / On-Premises Trust Boundary"]
        SRC["Package Source Share"] --> EXT["01-extract\nExport-PackageCorpus.ps1"]
        EXT --> CORP["Extracted Text Corpus"]
        EXT --> INV["inventory.csv"]
        CORP --> SCRUB["02-scrub\nInvoke-SecretScrub.ps1"]
        SCRUB --> CLEAN["Scrubbed Corpus"]
        SCRUB --> RREP["redaction-report.json / .md"]
        CLEAN --> AST["03-analyze\nInvoke-TemplateAstAudit.ps1"]
        AST --> AREP["audit-report.json / .md"]
    end

    subgraph Agent["AI Agent Workspace (Read-Only on Scrubbed Artifacts)"]
        AREP --> RES["Skill: corpus-researcher"]
        CLEAN --> RES
        INV --> RES
        RES --> SHEET["template-api-cheatsheet.md\n+ Modernization Backlog"]
        SHEET --> PKG["Skill: app-packager"]
        INV --> PKG
    end

    subgraph Verify["Ephemeral Verification & Staging"]
        PKG --> DET["05-stage\nNew-MecmDetectionScript.ps1"]
        PKG --> SBX["04-test\nInvoke-SandboxTest.ps1"]
        DET --> SBX
        SBX --> RESJSON["sandbox-results.json\n+ Pester / MSI / Event Logs"]
        RESJSON -->|On Failure| DBG["Skill: test-debugger"]
        DBG -->|Patch Script| PKG
        RESJSON -->|On Pass| PR["PR -> Sign -> MECM / Intune Pilot"]
    end
```

---

## Artifact Contracts

### 1. Binary Inventory (`inventory.csv`)
Produced by `scripts/01-extract/Export-PackageCorpus.ps1` at `<OutputPath>\inventory.csv`.

| Column | Type | Description |
| :--- | :--- | :--- |
| `PackageName` | string | Logical package folder name (unwraps a leading `packages/` directory when present) |
| `RelativePath` | string | Normalized relative path from `-SourcePath` (e.g., `packages/SampleApp-MSI/Files/setup.msi`) |
| `FileName` | string | File name including extension (`setup.msi`) |
| `Extension` | string | Lowercase file extension (`.msi`, `.exe`, `.mst`, `.cab`, etc.) |
| `SizeBytes` | int64 | File size in bytes |
| `InferredInstallerType` | string | Heuristic type: `MSI`, `MSI-Transform`, `MSI-Patch`, `EXE`, `MSIX`, `IntuneWin32`, `Archive`, `OversizedText`, or `Binary` |

### 2. Redaction Report (`redaction-report.json` & `redaction-report.md`)
Produced by `scripts/02-scrub/Invoke-SecretScrub.ps1`.

> **Security Contract**: Raw secret matches and raw source line contents are **never** written to `redaction-report.json` or `redaction-report.md`.

```json
{
  "GeneratedAtUtc": "2026-12-23T00:00:00Z",
  "RedactInternalHosts": true,
  "InternalDomains": [],
  "CustomRulesLoaded": 0,
  "Summary": {
    "FilesScanned": 8,
    "FilesModified": 4,
    "TotalRedactions": 9,
    "ByRule": {
      "LICENSE_KEY": 1,
      "PASSWORD": 3,
      "BEARER_TOKEN": 1
    }
  },
  "Findings": [
    {
      "File": "packages/SampleApp-MSI/Deploy-SampleAppMSI.ps1",
      "LineNumber": 18,
      "Rule": "LICENSE_KEY",
      "Placeholder": "REDACTED_LICENSE_KEY"
    }
  ]
}
```

### 3. AST Audit Report (`audit-report.json` & `audit-report.md`)
Produced by `scripts/03-analyze/Invoke-TemplateAstAudit.ps1` using `[System.Management.Automation.Language.Parser]::ParseFile`.

Top-level JSON structure:
- `GeneratedAtUtc`: ISO-8601 UTC timestamp.
- `ReferenceTemplate`: `{ RelativePath, FileName, Sha256, TotalFunctionsDefined }`.
- `Summary`: `{ TotalPackagesAnalyzed, TotalScriptsParsed, ParseErrorCount, ActiveFunctionCount, UnusedFunctionCount, TemplateCopiesFound, DriftedTemplateCount, TierCounts }`.
- `TemplateFunctions`:
  - `Active`: Array of `{ FunctionName, CallCount, Status, CallingPackages[], CallingFiles[] }`.
  - `Unused`: Array of `{ FunctionName, CallCount: 0, Status: "Unused", CallingPackages: [], CallingFiles: [] }`.
- `TemplateDrift`: Array of `{ PackageName, RelativePath, Sha256, MatchesReference, DriftStatus }` (`Identical` or `Drifted`).
- `RegistryOperations`: Array of `{ PackageName, RelativePath, LineNumber, Operation, Command, RegistryPath }`.
- `Packages`: Array of `{ PackageName, Scripts[], InstallerPatterns[], RegistryPaths[], TemplateDriftStatus, ComplexitySignals[], ComplexityScore, ReadinessTier, Reasoning }`.
- `ParseErrors`: Array of `{ RelativePath, LineNumber, Message }`.

### 4. Windows Sandbox Run Bundle (`sandbox-run.wsb` + `sandbox-results.json`)
Produced by `scripts/04-test/Invoke-SandboxTest.ps1` and executed inside Windows Sandbox by `harness/bootstrap-sandbox.ps1`.

- `sandbox-run.wsb`: Valid XML manifest mapping:
  - Package directory -> `C:\Package` (`ReadOnly = true`)
  - Generated harness + Pester suite -> `C:\Harness` (`ReadOnly = true`)
  - Output folder -> `C:\TestOutput` (`ReadOnly = false`)
- `sandbox-results.json`: Structured summary emitted to `C:\TestOutput\sandbox-results.json` containing:
  - `StartedAtUtc` / `CompletedAtUtc`: ISO-8601 UTC timestamps.
  - `Install`: `{ Context: "NT AUTHORITY\SYSTEM", ExitCode, DurationSeconds, LogFile, LastTaskResult, TaskCrashed, TimedOut, Diagnostic }`
  - `DetectionPostInstall`: `{ ExitCode, Stdout, Stderr, HasError, Detected }`
  - `PesterTier1And2`: `{ Status, Passed, Failed, Skipped, ResultsXml }` (or `Error` if Pester v5 is unavailable)
  - `PesterTier2NonAdmin`: `{ Context, IsAdmin, Passed, Failed, Skipped, ResultsXml, Error }` (when `SmokeTest` is configured)
  - `Uninstall`: `{ Context: "NT AUTHORITY\SYSTEM", ExitCode, DurationSeconds, LogFile, LastTaskResult, TaskCrashed, TimedOut, Diagnostic }`
  - `DetectionPostUninstall`: `{ ExitCode, Stdout, Stderr, HasError, Detected }`
  - `PesterPostUninstall`: `{ Status, Passed, Failed, Skipped, ResultsXml }`
  - `OverallPassed`: boolean

### 5. MECM / Intune Detection Script (`Detect-<App>.ps1`)
Produced by `scripts/05-stage/New-MecmDetectionScript.ps1`.

Follows the standard MECM / Intune Win32 PowerShell detection contract:
- **Detected**: Writes a non-empty single-line status string to `STDOUT` (`Detected: <AppName> <AppVersion>`) and exits with code `0`.
- **Not Detected**: Writes **nothing** to `STDOUT` and exits with code `0`.
- **Execution safety**: Compatible with Windows PowerShell 5.1 and PowerShell 7+, uses `[Microsoft.Win32.RegistryKey]::OpenBaseKey` with explicit `Registry64` and `Registry32` views (preventing WOW64 redirection bugs in 32-bit MECM/Intune hosts), normalizes 1/2/3/4-part and comma-separated Win32 versions, and supports optional `-PackageRevision` and `-UninstallDisplayNamePattern` checks without throwing unhandled exceptions.

---

## Related Guides

- For Git repository layout, binary artifact storage separation, `manifest.yaml` schema, and framework/app versioning across a packaging team, see [06 — Git Repository & Versioning Strategy](06-repo-and-versioning-strategy.md).
