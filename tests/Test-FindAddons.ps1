# Self-check for Find-NewAddons against the real AddOns folder (needs internet for CurseForge checks).
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-FindAddons.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\UpdaterCore.ps1')

# Same addon: same name, or the same repo / CurseForge / WoWInterface id (a list entry may be named differently from what the scan calls it).
function Test-Same($x, $y) {
    if ($x.name -eq $y.name) { return $true }
    $xi = @(@($x.projectId) + @($x.curseId) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $yi = @(@($y.projectId) + @($y.curseId) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    if (@($xi | Where-Object { $yi -contains $_ }).Count) { return $true }
    foreach ($id in 'repo', 'wowiId') { if ($x.$id -and $x.$id -eq $y.$id) { return $true } }
    return $false
}

$c = Read-Config
$tracked = @($c.addons)
# An addon that is installed but not on the list is a right offer; only one already on the list is a failure.
$offered = @(Find-NewAddons $c | Where-Object { -not $_.unchecked })
$dirs = @($tracked | ForEach-Object { $_.folder; $_.folders } | Where-Object { $_ })
$again = @($offered | Where-Object { $o = $_; @($o.folders | Where-Object { $dirs -contains $_ }).Count -or @($tracked | Where-Object { Test-Same $o.entry $_ }).Count })
if ($again.Count -ne 0) { throw "already-tracked addons were offered again: $($again.name -join ', ')" }
if ($offered.Count) { "note: installed but not on the list: $($offered.name -join ', ')" }

$known = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\known-addons.json') -Raw | ConvertFrom-Json; $known = @($known)
$fresh = $c.PSObject.Copy(); $fresh.addons = @()
$found = @(Find-NewAddons $fresh | Where-Object { -not $_.unchecked })
foreach ($a in $tracked) {
    if (@($found | Where-Object { (Test-Same $_.entry $a) -or $_.folders -contains $a.folder }).Count) { continue }
    # A GitHub addon added by its link can't be recognized from its folder, so a scan is right not to find it.
    if ($a.source -eq 'github' -and $known.repo -notcontains $a.repo) { "note: added by link, a scan can't find it: $($a.name)"; continue }
    throw "a fresh scan missed $($a.name)"
}
if (@($found | Where-Object { -not $_.entry.source }).Count) { throw 'a candidate has no source' }
'Find-NewAddons OK'
