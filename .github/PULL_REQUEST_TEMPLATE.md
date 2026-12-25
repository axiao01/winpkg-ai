## Summary
Briefly describe the problem this PR solves and the changes made.

## Changes
- 

## Verification
Check all items verified locally before requesting review:
- [ ] All `.ps1` / `.psm1` scripts parse with zero PowerShell AST errors.
- [ ] `powershell -NoProfile -ExecutionPolicy Bypass -File tests/Run-ToolkitVerification.ps1 -RequirePester` passes cleanly.
- [ ] `@('scripts', 'tests') | ForEach-Object { Invoke-ScriptAnalyzer -Path $_ -Recurse -Settings .PSScriptAnalyzerSettings.psd1 }` reports zero errors/warnings.
- [ ] Changes maintain **Windows PowerShell 5.1** and **PowerShell 7+** compatibility.
- [ ] Documentation (`README.md`, `docs/`, `CHANGELOG.md`) updated where schemas, parameters, or behavior changed.
- [ ] No real secrets, internal hostnames, or vendor binaries are included in the diff.

## Related Issues
Closes #
