---
name: corpus-researcher
description: Analyze a scrubbed legacy Windows application packaging corpus and AST audit report to produce a Dead-Code Matrix, Template Drift & Pain-Point Report, Automation Readiness Breakdown, and a compact Template API Cheat Sheet.
---

# Corpus Researcher Skill

Use this skill when onboarding a legacy enterprise MECM / Intune PowerShell packaging estate before authoring or migrating packages with AI.

## Pre-Flight Safety Gate (Mandatory)

Before reading **any** package files, verify that:
1. `Export-PackageCorpus.ps1` has already been run so no installer binaries (`.msi`, `.exe`, `.cab`, `.wim`, `.zip`) exist in the corpus directory.
2. `Invoke-SecretScrub.ps1` has already been run and `redaction-report.json` exists in the scrubbed corpus directory.
3. If either prerequisite is missing, **stop** and instruct the operator to run `01-extract` and `02-scrub` locally first.

## Inputs

- Scrubbed corpus directory (output of `scripts/02-scrub/Invoke-SecretScrub.ps1`)
- `inventory.csv` (output of `scripts/01-extract/Export-PackageCorpus.ps1`)
- `audit-report.json` and `audit-report.md` (output of `scripts/03-analyze/Invoke-TemplateAstAudit.ps1`)
- Reference template file (ONLY inspect signatures and implementations of functions listed in `TemplateFunctions.Active` — never load unused functions into your working summary)

## Step-by-Step Procedure

### Step 1: Run or Load the Deterministic AST Audit
If `audit-report.json` has not been generated yet, run:

```powershell
.\scripts\03-analyze\Invoke-TemplateAstAudit.ps1 `
    -CorpusPath <scrubbed-corpus-path> `
    -TemplateFileName <LegacyTemplate.ps1> `
    -OutputPath <audit-output-path>
```

### Step 2: Build the Dead-Code Matrix
From `audit-report.json` (`TemplateFunctions.Active` and `TemplateFunctions.Unused`):
- Quantify total functions defined vs. actively called vs. unused (`CallCount == 0`).
- Group unused functions by era/category (e.g., retired browsers/plugins, legacy OS helpers, superseded logging wrappers).
- Mark every unused function as **Excluded from AI Context** and a retirement candidate.

### Step 3: Analyze Template Drift & Recurring Pain Points
- Review `TemplateDrift` in `audit-report.json`. For each `Drifted` copy, diff it against the canonical reference template to determine **why** packagers forked it (e.g., timeout overrides, extra exit codes, custom logging paths, bug workarounds).
- Sample 5–10 representative scrubbed packages across `Tier-A-Simple`, `Tier-B-Moderate`, and `Tier-C-Complex`.
- Document recurring anti-patterns:
  - Hardcoded UNC paths or missing `$PSScriptRoot` resolution
  - `HKCU` writes executed under `NT AUTHORITY\SYSTEM`
  - Missing uninstall routines or orphaned registry tattoos
  - Swallowed vendor exit codes or missing `3010` reboot handling
  - Unstructured `Start-Process` calls bypassing the standard wrapper

### Step 4: Produce the Automation Readiness Breakdown
Combine `Packages` from `audit-report.json` with `inventory.csv`:
- **Tier-A-Simple**: Recommend as **Wave 1** quick wins for `app-packager`.
- **Tier-B-Moderate**: Recommend as **Wave 2** (AI-authored with human review of transforms/switches/configs).
- **Tier-C-Complex**: Recommend as **Wave 3** (requires human design notes for user-context hooks, services, or multi-installer sequencing before AI authoring).

### Step 5: Distill the 1–2 Page Template API Cheat Sheet
Using `agents/templates/template-api-cheatsheet.md`, inspect **only** the `Active` functions in the reference template and produce a concise cheat sheet containing:
- Exact function names, parameter types, defaults, and return values
- Expected logging/tattoo conventions
- One minimal copy-paste install + uninstall skeleton
- Explicit "Do Not Use / Deprecated" list naming the top unused functions

## Required Deliverables

Return four structured sections (or write them to the requested output folder):
1. **Dead-Code Matrix** (Active vs. Unused table + % reduction in API surface)
2. **Template Drift & Pain-Point Report** (root causes of template forks + top estate anti-patterns)
3. **Automation Readiness Breakdown** (Tier-A / Tier-B / Tier-C counts, representative packages, wave plan)
4. **Template API Cheat Sheet** (filled from `agents/templates/template-api-cheatsheet.md`, kept strictly under ~150 lines so downstream packaging agents stay fast and accurate)
