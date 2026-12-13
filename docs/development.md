# Development

Contributor tooling is not part of the administrator quickstart.

## Validate

From the repository root:

```powershell
$errors = @()
Get-ChildItem . -Recurse -File | Where-Object Extension -In '.ps1', '.psm1', '.psd1' | ForEach-Object {
  $tokens = $null
  $parseErrors = $null
  [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$parseErrors) | Out-Null
  $errors += @($parseErrors)
}
if ($errors.Count) { throw ($errors | Format-List | Out-String) }

az bicep install --version v0.46.1
if ($LASTEXITCODE -ne 0) { throw 'Bicep installation failed.' }
$bicepVersion = az bicep version
if ($LASTEXITCODE -ne 0 -or $bicepVersion -notmatch '^Bicep CLI version 0\.46\.1(?:\s|$)') {
  throw 'Expected Bicep CLI v0.46.1.'
}
az bicep build --file .\infra\main.bicep --no-restore
if ($LASTEXITCODE -ne 0) { throw 'Bicep compilation failed.' }
git diff --exit-code -- .\infra\main.json
```

Also parse `infra/main.parameters.json`, validate every relative Markdown link, scan for credentials and device-code authentication, and confirm the checkout remains clean. The generated `infra/main.json` is tracked and must be committed only when it exactly matches `infra/main.bicep`.

## Publication

Before publication, initialize into a fresh directory with the public quickstart, review the prompted values, confirm the post-provision hook uses only administrator tooling, run the safe preflight job, and verify default cleanup behavior. Do not enable deletion for a smoke test.

Regenerate the tracked ARM template with Bicep v0.46.1 using `bicep build infra/main.bicep`. The validation workflow compares the compiled template byte for byte.
