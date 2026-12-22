# Self-check: every .ps1 file in the repo parses without errors (no code is run).
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-Parse.ps1
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot -Parent
$fail = 0
foreach ($f in @(Get-ChildItem -LiteralPath $src -Recurse -Filter *.ps1 -File)) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    $rel = $f.FullName.Substring($src.Length).TrimStart('\','/')
    if ($errors -and $errors.Count -gt 0) {
        foreach ($e in $errors) { "FAIL  $rel line $($e.Extent.StartLineNumber): $($e.Message)" }
        $fail++
    } else { "ok    $rel" }
}
if ($fail) { "$fail file(s) with parse errors"; exit 1 }
'ALL OK'
