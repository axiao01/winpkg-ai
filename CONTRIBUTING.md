# Contributing to winpkg-ai

Thank you for your interest in contributing to **winpkg-ai**. We welcome bug fixes, PowerShell tooling improvements, documentation updates, and new agent skill refinements.

## Development Principles

1. **Deterministic tooling first, AI skills second**: If a task can be solved reliably with PowerShell AST parsing, regex, or Windows APIs, implement it in `scripts/` rather than relying on LLM prompting.
2. **Windows PowerShell 5.1 & PowerShell 7+ compatibility**: Enterprise MECM and Intune endpoints still execute scripts under Windows PowerShell 5.1 (`powershell.exe`). All scripts under `scripts/` and `tests/` must run cleanly on both **Windows PowerShell 5.1** and **PowerShell 7+**.
   - Avoid PowerShell 7-only syntax (`??`, `?.`, ternary `?:`, `Join-Path` with 3+ positional arguments, `ConvertFrom-Json -AsHashtable`).
   - Always include comment-based help (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`, `.EXAMPLE`).
   - Keep zero external module dependencies in core scripts (except Pester v5 inside `scripts/04-test/pester/`).
3. **Enterprise safety by default**:
   - Never commit real vendor binaries, proprietary enterprise templates, internal hostnames, or real secrets.
   - Any synthetic test data in `examples/` must use clearly fake placeholder values (e.g. `FAKE-1234-5678-9012`, `DummyPass123!`, `Contoso`).
   - Redaction reports must never log raw matched secrets.

## Local Verification

Before opening a pull request, run the built-in verification suite:

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Run-ToolkitVerification.ps1
```

If you also have PowerShell 7+ installed, verify with `pwsh`:

```powershell
pwsh -NoProfile -File .\tests\Run-ToolkitVerification.ps1
```

All syntax checks and end-to-end pipeline assertions must pass with exit code `0`.

## Pull Request Process

1. Fork the repository and create a feature branch from `main`.
2. Make focused, well-scoped changes with clear commit messages.
3. Update relevant documentation in `docs/` or `agents/` when changing script parameters or output schemas.
4. Run `tests/Run-ToolkitVerification.ps1` and confirm all checks pass.
5. Open a Pull Request describing the motivation, changes made, and verification results.

## Code of Conduct

All contributors are expected to follow our [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
