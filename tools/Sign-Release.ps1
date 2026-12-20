<#
  Signs a Grumpy Shark Updater release, so players' updaters can tell it really came from you.
  For imtehbst only. Run it on your own PC, in your git clone. See "Making a release" in README.md.

  Once, to switch signing on:
    powershell -ExecutionPolicy Bypass -File tools\Sign-Release.ps1 -NewKey
  Every release (after committing the new VERSION):
    powershell -ExecutionPolicy Bypass -File tools\Sign-Release.ps1

  The PRIVATE key stays on your PC, outside this folder. Never upload it, email it, or put it in Git or a shared
  folder: anyone who has it can push updates to every player. Keep a backup copy on a USB stick: if it's lost,
  players can't update in one click any more and must download the ZIP by hand once.
#>
param(
    [switch]$NewKey,
    [string]$KeyPath = (Join-Path ([Environment]::GetFolderPath('UserProfile')) (Join-Path 'GrumpySharkSigning' 'grumpy-shark-release.private.xml')),
    [string]$Zip,      # sign this zip instead of building one from git (its VERSION file says which version it is)
    [string]$OutDir    # default: release-out in the repo (ignored by git)
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$core = Join-Path $repo 'UpdaterCore.ps1'
$keyLine = '(?m)^\$script:AppSigningKey = ''([^'']*)''\r?$'
if (-not $OutDir) { $OutDir = Join-Path $repo 'release-out' }

function Stop-With($msg) { Write-Host $msg -ForegroundColor Red; exit 1 }
function Get-FullPath($p) { [IO.Path]::GetFullPath($p) }
function Get-EmbeddedKey { $m = [regex]::Match([IO.File]::ReadAllText($core), $keyLine); if (-not $m.Success) { Stop-With "Can't find the AppSigningKey line in UpdaterCore.ps1." }; $m.Groups[1].Value }

$keyFull = Get-FullPath $KeyPath
$repoFull = (Get-FullPath $repo).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
if ($keyFull.StartsWith($repoFull, [StringComparison]::OrdinalIgnoreCase)) {
    Stop-With "The private key must live OUTSIDE the updater folder (it would end up on GitHub). Pick another -KeyPath."
}

if ($NewKey) {
    if (Test-Path -LiteralPath $keyFull) { Stop-With "You already have a key at $keyFull. Making a new one would stop players' updaters trusting your releases - keep using it." }
    if (Get-EmbeddedKey) { Stop-With "UpdaterCore.ps1 already has a signing key. If you lost the private key, ask Claude for the key-change steps - don't just make a new one." }
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider 3072
    try {
        $rsa.PersistKeyInCsp = $false
        $private = $rsa.ToXmlString($true); $public = $rsa.ToXmlString($false)
    } finally { $rsa.Dispose() }
    New-Item -ItemType Directory -Force (Split-Path $keyFull -Parent) | Out-Null
    [IO.File]::WriteAllText($keyFull, $private)
    $text = [IO.File]::ReadAllText($core)
    $text = [regex]::Replace($text, $keyLine, { param($m) $m.Value.Replace("''", "'$public'") }, 'None')
    [IO.File]::WriteAllText($core, $text)
    if ((Get-EmbeddedKey) -ne $public) { Stop-With "Couldn't write the public key into UpdaterCore.ps1." }
    Write-Host "Private key saved to: $keyFull" -ForegroundColor Green
    Write-Host "Public key written into UpdaterCore.ps1 - commit and push that change." -ForegroundColor Green
    Write-Host ''
    Write-Host '  KEEP THE PRIVATE KEY SECRET. Never upload, email or share it, and never copy it into this folder.' -ForegroundColor Yellow
    Write-Host '  Copy it to a USB stick as a backup. Without it you can''t sign updates, and players would have to' -ForegroundColor Yellow
    Write-Host '  download the ZIP by hand once.' -ForegroundColor Yellow
    exit 0
}

# ---- sign a release ----
if (-not (Test-Path -LiteralPath $keyFull)) { Stop-With "No private key at $keyFull. Run with -NewKey once first (or point -KeyPath at your backup)." }
$public = Get-EmbeddedKey
if (-not $public) { Stop-With 'Signing is not switched on yet: run with -NewKey first, then commit UpdaterCore.ps1.' }
$rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
$rsa.PersistKeyInCsp = $false
try {
    $rsa.FromXmlString([IO.File]::ReadAllText($keyFull))
    if ($rsa.ToXmlString($false) -ne $public) { Stop-With "Your private key doesn't match the public key in UpdaterCore.ps1. Wrong key file?" }

    if (-not $Zip) {
        Push-Location $repo
        try {
            if (git status --porcelain) { Stop-With 'You have uncommitted changes. Commit (and push) them first, so the release matches GitHub.' }
            $ErrorActionPreference = 'Continue'; $up = git rev-parse '@{u}' 2>$null; $ErrorActionPreference = 'Stop'   # no upstream is fine
            if ($up -and $up -ne (git rev-parse HEAD)) { Write-Host 'Warning: this commit is not the same as GitHub''s copy of your branch - push before you make the release.' -ForegroundColor Yellow }
            $version = (git show HEAD:VERSION | Select-Object -First 1).Trim()
            New-Item -ItemType Directory -Force $OutDir | Out-Null
            $Zip = Join-Path $OutDir ('grumpy-shark-updater-{0}.zip' -f $version)
            git archive --format=zip --prefix="grumpy-shark-updater-$version/" -o $Zip HEAD
            if ($LASTEXITCODE) { Stop-With 'git archive failed.' }
        } finally { Pop-Location }
    }
    $Zip = Get-FullPath $Zip

    # Read the version and check it's really the updater, from the zip itself.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $tops = @($z.Entries | ForEach-Object { ($_.FullName -split '/')[0] } | Select-Object -Unique)
        if ($tops.Count -ne 1) { Stop-With 'The zip must hold exactly one top folder (like GitHub''s own zips).' }
        $ver = $z.GetEntry("$($tops[0])/VERSION"); $uc = $z.GetEntry("$($tops[0])/UpdaterCore.ps1")
        if (-not $ver -or -not $uc) { Stop-With "That zip isn't Grumpy Shark Updater (no VERSION / UpdaterCore.ps1)." }
        $r = New-Object IO.StreamReader($ver.Open()); try { $version = $r.ReadLine().Trim() } finally { $r.Dispose() }
        $r = New-Object IO.StreamReader($uc.Open()); try { $zipCore = $r.ReadToEnd() } finally { $r.Dispose() }
    } finally { $z.Dispose() }
    if ($version -notmatch '^\d+(\.\d+){1,3}$') { Stop-With "VERSION in the zip ('$version') isn't a version number." }
    $m = [regex]::Match($zipCore, $keyLine)
    if (-not $m.Success -or $m.Groups[1].Value -ne $public) { Stop-With 'The UpdaterCore.ps1 inside the zip has no (or a different) signing key - players would stop getting signed updates. Commit the key first.' }

    # Same functions the players' updater uses, so what's signed here is exactly what it checks.
    . $core
    if (-not (Get-Command Get-ReleaseStatement -ErrorAction SilentlyContinue)) { Stop-With "Couldn't load UpdaterCore.ps1." }
    $sig = [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes((Get-ReleaseStatement $version $Zip)), 'SHA256'))
} finally { $rsa.Dispose() }

$expected = 'grumpy-shark-updater-{0}.zip' -f $version
if ((Split-Path $Zip -Leaf) -ne $expected) { Stop-With "Name the zip $expected (the updater looks for that name)." }
if (-not $sig) { Stop-With 'Signing failed. Do not publish.' }
$sigPath = "$Zip.sig"
[IO.File]::WriteAllText($sigPath, $sig)
if (-not (Test-ReleaseSignature $Zip $version ([IO.File]::ReadAllText($sigPath)) $public)) { Stop-With 'Self-check failed: the signature does not verify. Do not publish.' }

Write-Host "Signed version $version." -ForegroundColor Green
Write-Host 'Upload BOTH of these files to the GitHub release for tag v' -NoNewline; Write-Host $version
Write-Host "  $Zip"
Write-Host "  $sigPath"
