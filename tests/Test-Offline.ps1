# Self-check (offline): version comparison, path helpers and the zip path-traversal guard.
# Works in a throwaway folder whose path has spaces in it - never touches the real AddOns, addons.json or TEMP.
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-Offline.ps1
# Also runs under PowerShell 7 on Linux/macOS: there the throwaway copy of UpdaterCore.ps1 gets two small
# Windows-only lines swapped (the Startup folder and one "\x" path); the real file is never changed.
# "known" lines are bugs found by these tests that are not fixed yet: they print but don't fail the run.
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot -Parent
$onWindows = -not (Test-Path variable:IsWindows) -or $IsWindows   # Windows PowerShell 5.1 has no $IsWindows
# %TEMP% can be the 8.3 short form (C:\Users\STYLES~1\...) while the updater resolves the long form, so expand it first.
function Get-LongPath([string]$p) {
    $full = [IO.Path]::GetFullPath($p)
    if (-not $onWindows) { return $full }
    try {
        if (-not ('GsuTest.Native' -as [type])) {
            Add-Type -Namespace GsuTest -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] public static extern uint GetLongPathNameW(string s, System.Text.StringBuilder b, uint n);'
        }
        $sb = New-Object System.Text.StringBuilder 32768
        $n = [GsuTest.Native]::GetLongPathNameW($full, $sb, $sb.Capacity)
        if ($n -gt 0 -and $n -lt $sb.Capacity) { return $sb.ToString() }
    } catch { }
    $full
}
$tempRoot = Get-LongPath $(if ($env:TEMP) { $env:TEMP } else { [IO.Path]::GetTempPath() })
$box = Join-Path $tempRoot ('gsu offline ' + [guid]::NewGuid().ToString('N'))
$app = Join-Path $box 'app'
New-Item -ItemType Directory $app, (Join-Path $box 'temp dir') | Out-Null
$fail = 0; $known = 0
function Check($ok, $what) { if ($ok) { "ok    $what" } else { "FAIL  $what"; $script:fail++ } }
function Known($ok, $what) { if ($ok) { "ok    $what (known bug is fixed now: move this to Check)" } else { "known $what"; $script:known++ } }
function Get-Failure([scriptblock]$b) { try { & $b | Out-Null; '' } catch { $_.Exception.Message } }
function Join { $p = $args[0]; foreach ($x in @($args | Select-Object -Skip 1)) { $p = Join-Path $p $x }; $p }   # Join-Path takes only two parts in 5.1

$core = Get-Content (Join-Path $src 'UpdaterCore.ps1') -Raw
if (-not $onWindows) {
    $core = $core.Replace('"$w\x"', '"$w/x"').Replace("[Environment]::GetFolderPath('Startup')", "'$box'")
}
Set-Content -LiteralPath (Join-Path $app 'UpdaterCore.ps1') $core
Set-Content -LiteralPath (Join-Path $app 'VERSION') '1.0.9'
$oldTemp = $env:TEMP
$env:TEMP = Join-Path $box 'temp dir'   # New-WorkFolder makes (and tidies) its folders here, not in the real TEMP
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-Zip($path, [string[]]$entries) {
    $z = [IO.Compression.ZipFile]::Open($path, 'Create')
    foreach ($e in $entries) { $w = New-Object IO.StreamWriter($z.CreateEntry($e).Open()); $w.Write('## Version: new'); $w.Dispose() }
    $z.Dispose()
}
function New-Toc($dir, $text) { New-Item -ItemType Directory $dir -Force | Out-Null; Set-Content -LiteralPath (Join-Path $dir ((Split-Path $dir -Leaf) + '.toc')) $text }
function Get-Url($file) { (New-Object Uri $file).AbsoluteUri }   # file:// link, so "downloads" stay on this PC

try {
    . (Join-Path $app 'UpdaterCore.ps1')
    Check ($AppVersion -eq '1.0.9') "VERSION file is read ($AppVersion)"

    # ---------- version comparison: the "New version available" link ----------
    function Get-Json($url) { [pscustomobject]@{ tag_name = $script:tag; html_url = 'https://example.invalid/r'; zipball_url = 'https://example.invalid/z' } }
    function Offer($tag) { $script:tag = $tag; $u = Get-AppUpdate; if ($u) { $u.version } else { '' } }
    Check ((Offer 'v1.0.10') -eq '1.0.10') '1.0.10 is newer than 1.0.9 (compared as numbers, not text)'
    Check ((Offer '1.0.10') -eq '1.0.10') 'a tag without the v works too'
    Check ((Offer 'V1.0.10') -eq '1.0.10') 'a capital V is stripped as well'
    Check ((Offer 'v1.1') -eq '1.1') 'a two-part tag (v1.1) counts as newer than 1.0.9'
    Check ((Offer 'v2.0.0') -eq '2.0.0') 'a major version bump is offered'
    Check ((Offer 'v1.0.9') -eq '') 'the same version is not offered'
    Check ((Offer 'v1.0.8') -eq '') 'an older release is never offered (no downgrade)'
    Check ((Offer 'v1.0.10-beta') -eq '') 'a pre-release style tag is not offered (fails closed)'
    Check ((Offer 'v2') -eq '') 'a one-number tag (v2) cannot be read as a version and is not offered (fails closed)'
    Check ((Offer 'latest') -eq '') 'a tag that is not a version is not offered'
    Check ((Offer '') -eq '') 'a release with no tag is not offered'
    function Get-Json($url) { throw [Net.WebException]'offline' }
    Check ((Offer 'v9.9.9') -eq '') 'no internet: no offer and no error'
    function Get-Json($url) { [pscustomobject]@{ tag_name = $script:tag; html_url = 'h'; zipball_url = 'z' } }
    $script:AppVersion = '1.0.10'
    Check ((Offer 'v1.0.9') -eq '') '1.0.9 is older than 1.0.10'
    Check ((Offer 'v1.0.11') -eq '1.0.11') '1.0.11 is newer than 1.0.10'
    $script:AppVersion = ''
    Check ((Offer 'v9.9.9') -eq '') 'no VERSION file: never offers an update'
    $script:AppVersion = '1.0.9'

    # addon versions: any change from what was installed counts as an update (sites don't all use numbers)
    $cfg = [pscustomobject]@{ addonsPath = (Join $box 'none'); flavor = 'forever'; addons = @() }
    $addon = [pscustomobject]@{ name = 'A'; source = 'github'; repo = 'x/y' }
    function Get-Latest($config, $addon) { @{ version = $script:latestVer; url = 'https://example.invalid/a.zip'; file = 'a.zip' } }
    function Status($installed, $latest) { $script:latestVer = $latest; (Get-AddonStatus $cfg $addon @{ A = $installed } $box).status }
    Check ((Status 'v1.0.9' 'v1.0.10') -eq 'update') 'addon v1.0.9 -> v1.0.10 is an update'
    Check ((Status 'v1.0.10' 'v1.0.10') -eq 'current') 'addon on the same version is current'
    Check ((Status 'Plater-v664' 'Plater-v665') -eq 'update') 'addon with a name in its version is an update'
    Check ((Status 'v1.0.10' 'v1.0.9') -eq 'update') 'an author pulling a release back is offered too (any change counts)'
    function Get-Latest($config, $addon) { throw 'site down' }
    $r = Get-AddonStatus $cfg $addon @{ A = 'v1' } $box
    Check ($r.status -eq 'error' -and $r.message -eq 'site down') 'a site error becomes an error row, not a crash'

    # adding by link or Project ID: only a real answer may say "no release"; a network problem has to say so instead
    $cfOther = [pscustomobject]@{ data = @([pscustomobject]@{ id = 1; releaseType = 1; isEarlyAccessContent = $false; gameVersionTypeIds = @(517); dateCreated = '2026-12-01'; displayName = 'r1'; fileName = 'r1.zip' }) }
    $cfg | Add-Member -NotePropertyName curseforgeGameVersionTypeId -NotePropertyValue 88568
    $wasJson = ${function:Get-Json}
    function Get-Json($url) {   # fails the way a real download does: through Wait-Task, so the error arrives wrapped
        if (-not $script:webError) { return $cfOther }
        $t = New-Object 'Threading.Tasks.TaskCompletionSource[string]'
        $t.SetException((New-Object Net.WebException $script:webError))
        Wait-Task $t.Task
    }
    foreach ($case in @(
            @{ what = 'offline'; error = "The remote name could not be resolved: 'example.invalid'" },
            @{ what = 'refused with 403 (hourly limit)'; error = 'The remote server returned an error: (403) Forbidden.' })) {
        $script:webError = $case.error
        $msg = Get-Failure { New-GithubEntry $cfg 'https://github.com/owner/repo' }
        Check ($msg -eq "GitHub couldn't be checked for owner/repo. ($($case.error))") "GitHub link, $($case.what): says it couldn't be checked ($msg)"
        $msg = Get-Failure { New-CurseforgeEntry $cfg '61284' }
        Check ($msg -eq "CurseForge couldn't be checked for CurseForge 61284. ($($case.error))") "CurseForge ID, $($case.what): says it couldn't be checked ($msg)"
    }
    $script:webError = 'The remote server returned an error: (404) Not Found.'
    $msg = Get-Failure { New-GithubEntry $cfg 'https://github.com/owner/repo' }
    Check ($msg -eq 'owner/repo has no published releases to download.') "GitHub link, 404: no published releases ($msg)"
    $msg = Get-Failure { New-CurseforgeEntry $cfg '61284' }
    Check ($msg -eq 'CurseForge has no addon with Project ID 61284. Check the number.') "CurseForge ID, 404: no such addon ($msg)"
    $script:webError = ''
    $msg = Get-Failure { New-CurseforgeEntry $cfg '61284' }
    Check ($msg -eq 'CurseForge 61284 has no WoW forever release on CurseForge.') "CurseForge ID with files for other versions only: no forever release ($msg)"

    # Find my addons: "No WoW Forever version" only when the site really answered that
    $fa = Join $box 'find' 'AddOns'; New-Toc (Join $fa 'CurseOne') "## Title: Curse One`n## X-Curse-Project-ID: 987654"
    $cfg.addonsPath = $fa
    foreach ($case in @(@{ error = "The remote name could not be resolved: 'example.invalid'"; names = 'Curse One,WoWInterface addons' }, @{ error = ''; names = '' })) {
        $script:webError = $case.error
        $f = @(Find-NewAddons $cfg); $one = $f | Where-Object { $_.name -eq 'Curse One' }
        Check ($one -and -not $one.available -and (@($f | Where-Object { $_.unchecked } | ForEach-Object { $_.name }) -join ',') -eq $case.names) "Find my addons, site error '$($case.error)': couldn't be checked = '$($case.names)'"
    }
    $script:webError = ''; $cfg.addonsPath = Join $box 'none'
    ${function:Get-Json} = $wasJson

    # the window's version text: Format-Version lives in Addon-Updater.ps1, which builds the window when run,
    # so only that one function is lifted out of it
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $src 'Addon-Updater.ps1'), [ref]$null, [ref]$null)
    $fv = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Format-Version' }, $true)
    . ([scriptblock]::Create($fv.Extent.Text))
    Check ((Format-Version 'Plater-v664') -eq 'v664') 'Format-Version: Plater-v664 -> v664'
    Check ((Format-Version 'bundle/v12.11.1+v1.1.3') -eq 'v12.11.1+v1.1.3') 'Format-Version: bundle/v12.11.1+v1.1.3 -> v12.11.1+v1.1.3'
    Check ((Format-Version 'DungeonJournal2.1.0') -eq '2.1.0') 'Format-Version: DungeonJournal2.1.0 -> 2.1.0'
    Check ((Format-Version 'v1.0.10') -eq 'v1.0.10' -and (Format-Version '1.0.10') -eq '1.0.10') 'Format-Version leaves plain versions alone'
    Check ((Format-Version 'Questie-v9.5.1-forever') -eq 'v9.5.1-forever') 'Format-Version keeps a pre-release/flavor suffix'
    Check ((Format-Version 'r123') -eq 'r123') 'Format-Version keeps an r-number'
    Check (-not (Format-Version '') -and -not (Format-Version $null)) 'Format-Version: empty stays empty'

    # ---------- path helpers ----------
    Check ($null -eq (Get-TocVersion (Join $box 'no such folder'))) 'Get-TocVersion: missing folder -> nothing'
    Check ($null -eq (Get-TocField (Join $box 'no such folder') 'Title')) 'Get-TocField: missing folder -> nothing'
    Check ((Read-State).Count -eq 0) 'Read-State: no state.json -> empty'
    Check (@(Restore-LastBackup $cfg).Count -eq 0) 'Undo with no backups folder -> nothing restored, no error'
    Check ((Get-Failure { Remove-OldBackups }) -eq '') 'Remove-OldBackups with no backups folder -> no error'
    Check ($null -eq (Find-AddonsPath ('_nothing_' + [guid]::NewGuid().ToString('N')))) 'Find-AddonsPath: no WoW folder -> nothing (no error)'
    $c = Read-Config
    Check ((Test-Path -LiteralPath $ConfigPath) -and $c.addons.Count -eq 0 -and $c.flavor -eq 'forever') 'Read-Config: first run makes a blank addons.json'
    Save-Config $c; Save-Config $c
    Check (Test-Path -LiteralPath "$ConfigPath.bak") 'Save-Config keeps addons.json.bak'
    # Windows PowerShell 5.1 reads a file without a byte order mark as ANSI, so letters like e-acute came back garbled: the
    # AddOns folder was "not found" on every start. Read here the way 5.1 does, so this catches it in PowerShell 7 too.
    $odd = "D:\Jeux $([char]0xE9)t$([char]0xE9)\AddOns"
    $c.addonsPath = $odd; Save-Config $c; Save-State @{ $odd = 'v1' }
    foreach ($p in $ConfigPath, $StatePath) {
        $r = New-Object IO.StreamReader $p, ([Text.Encoding]::GetEncoding(28591)), $true
        try { $j = $r.ReadToEnd() | ConvertFrom-Json } finally { $r.Dispose() }
        Check ($(if ($p -eq $ConfigPath) { $j.addonsPath } else { $j.PSObject.Properties.Name }) -ceq $odd) "$(Split-Path $p -Leaf): accented letters survive being saved and read by 5.1"
    }
    Check ((Read-Config).addonsPath -ceq $odd -and (Read-State)[$odd] -eq 'v1') 'Read-Config and Read-State get accented letters back'
    # A save cut short (disk full) leaves addons.json damaged. The next save must not copy that over the good .bak.
    $one = [pscustomobject]@{ name = 'One'; source = 'github'; folder = 'One'; hold = $false }
    foreach ($t in '', '{ "addons": [ {', 'null', '{}', '[]') {
        $c.addons = @($one); $c.addonsPath = 'good'; Save-Config $c; Save-Config $c
        [IO.File]::WriteAllText($ConfigPath, $t); $c.addonsPath = 'newer'; Save-Config $c
        Check ((Get-Content -LiteralPath "$ConfigPath.bak" -Raw) -match 'good' -and (Read-Config).addonsPath -eq 'newer') "a damaged addons.json ('$t') never replaces the good addons.json.bak"
        [IO.File]::WriteAllText($ConfigPath, $t); $msg = Get-Failure { Read-Config }
        Check ($msg -like "addons.json is damaged*rename it to addons.json*") "addons.json with no list in it ('$t') says so and points to the .bak ($msg)"
    }
    # addons.json deleted: the app makes a blank one, finds the AddOns folder and saves. The old list must still be in the .bak.
    Remove-Item -LiteralPath $ConfigPath
    $c = Read-Config; $c.addonsPath = 'found'; Save-Config $c; Save-Config $c
    Check (@((Get-Content -LiteralPath "$ConfigPath.bak" -Raw | ConvertFrom-Json).addons)[0].name -eq 'One') 'a blank list never replaces a .bak with addons in it'
    # one addon on the list stays a list, and with no .bak yet a save makes one again
    Remove-Item -LiteralPath "$ConfigPath.bak"
    $c.addons = @($one); Save-Config $c
    Check ((Test-Path -LiteralPath "$ConfigPath.bak") -and [IO.File]::ReadAllText($ConfigPath) -match '"addons":\s*\[' -and @((Read-Config).addons).Count -eq 1) 'a list of one is saved and read back as a list; a missing .bak is made again'
    # Files saved by 1.0.11 and older have no byte order mark: they must read right as they are (this one can only fail on 5.1).
    $c.addonsPath = $odd
    [IO.File]::WriteAllText($ConfigPath, ($c | ConvertTo-Json -Depth 5)); [IO.File]::WriteAllText($StatePath, (@{ $odd = 'v1' } | ConvertTo-Json))
    Check ((Read-Config).addonsPath -ceq $odd -and (Read-State)[$odd] -eq 'v1') 'files saved without a byte order mark by an older version read right too'
    Remove-Item -LiteralPath $ConfigPath, "$ConfigPath.bak"; $c = Read-Config
    Remove-Item -LiteralPath $StatePath

    $toc = Join $box 'WoW' '_forever_' 'Interface' 'AddOns' 'Spaced Addon'
    New-Toc $toc "## Title: |cff308530Spaced|r Addon`n## Version: 1.2.3"
    Check ((Get-TocVersion $toc) -eq '## Version: 1.2.3') 'Get-TocVersion reads a folder with spaces'
    Check ((Get-TocVersion ($toc + [IO.Path]::DirectorySeparatorChar)) -eq '## Version: 1.2.3') 'Get-TocVersion: trailing slash on the folder is fine'
    Check ((Format-TocTitle (Get-TocField $toc 'Title')) -eq 'Spaced Addon') 'Get-TocField + Format-TocTitle strip colour codes'

    # Expand-Release: the file name and version come from a website, so they must not steer where files go
    $zip = Join $box 'dl.zip'; New-Zip $zip 'Good/Good.toc'
    $work = New-WorkFolder
    Check ($work.StartsWith((Join-Path $box 'temp dir'))) 'New-WorkFolder uses TEMP (a folder with spaces here)'
    $evil = @{ version = 'v1/../../..'; url = (Get-Url $zip); file = '../../outside.zip' }
    $f = @(Expand-Release $evil $work)
    $root = (Resolve-Path -LiteralPath $work).Path
    Check ($f.Count -eq 1 -and $f[0].FullName.StartsWith($root)) "Expand-Release: ../ in the file name and version stays inside the work folder ($(Split-Path (Split-Path $f[0].FullName -Parent) -Leaf))"
    Check (-not (Test-Path -LiteralPath (Join (Split-Path $box -Parent) 'outside.zip')) -and -not (Test-Path -LiteralPath (Join $box 'outside.zip'))) 'nothing was written outside the work folder'
    # (PowerShell 7 on Linux can't Get-Item a file whose name starts with "..", so there this may be refused instead)
    $script:f2 = @()
    $msg = Get-Failure { $script:f2 = @(Expand-Release @{ version = '..'; url = (Get-Url $zip); file = '..' } $work) }
    Check (($msg -and -not $f2) -or ($f2.Count -eq 1 -and $f2[0].FullName.StartsWith($root))) 'Expand-Release: a file name and version of just ".." stays inside too (or is refused)'
    Check (-not (Get-ChildItem -LiteralPath (Join-Path $box 'temp dir') | Where-Object { $_.Name -notlike 'wow-updater-*' })) 'nothing landed next to the work folder'
    Remove-Item -LiteralPath $zip
    $again = @(Expand-Release $evil $work)
    Check ($again.Count -eq 1) 'Expand-Release reuses what it already unpacked (no second download)'
    $emptyZip = Join $box 'empty.zip'; New-Zip $emptyZip 'readme.txt'
    Check ((Get-Failure { Expand-Release @{ version = 'e'; url = (Get-Url $emptyZip); file = 'e.zip' } $work }) -eq 'download had no addon folders') 'a zip with no folders gives a clear error'
    $html = Join $box 'error-page.zip'; Set-Content -LiteralPath $html '<html>rate limited</html>'
    Check ((Get-Failure { Expand-Release @{ version = 'h'; url = (Get-Url $html); file = 'h.zip' } $work }) -ne '') 'a download that is not a zip (an error page) is refused'
    # a window left open for over a day: a second updater's tidy-up deletes the work folder it is still using
    (Get-Item -LiteralPath $work).LastWriteTime = (Get-Date).AddDays(-2)
    [void](New-WorkFolder)
    Check (-not (Test-Path -LiteralPath $work)) 'New-WorkFolder tidies up a work folder older than a day'
    $dayZip = Join $box 'day.zip'; New-Zip $dayZip 'Good/Good.toc'
    $script:f3 = @()
    $msg = Get-Failure { $script:f3 = @(Expand-Release @{ version = 'd'; url = (Get-Url $dayZip); file = 'd.zip' } $work) }
    Check ($msg -eq '' -and $f3.Count -eq 1 -and $f3[0].Name -eq 'Good') "Expand-Release: a deleted work folder is made again and the download works ($msg)"

    # Install-Addon into AddOns folders with spaces, a trailing slash, and one that is missing
    $zip = Join $box 'release.zip'; New-Zip $zip 'MyAddon/MyAddon.toc'
    $latest = @{ version = 'v2'; url = (Get-Url $zip); file = 'release.zip' }
    $n = 0
    foreach ($case in @(
            @{ what = 'AddOns path with spaces'; path = (Join $box 'World of Warcraft' '_forever_' 'Interface' 'AddOns') },
            @{ what = 'AddOns path with a trailing slash'; path = (Join $box 'WoW2' 'AddOns') + [IO.Path]::DirectorySeparatorChar })) {
        $ap = $case.path; $n++
        New-Toc (Join-Path $ap 'MyAddon') '## Version: old'
        $a = [pscustomobject]@{ name = 'MyAddon'; source = 'github'; folder = 'MyAddon'; hold = $false }
        $cf = [pscustomobject]@{ addonsPath = $ap; flavor = 'forever'; addons = @($a) }
        $bk = Join $box 'backups' "case $n"
        $names = @(Install-Addon $cf $a $latest (New-WorkFolder) $bk)
        Check ($names -contains 'MyAddon' -and (Get-TocVersion (Join-Path $ap 'MyAddon')) -eq '## Version: new') "$($case.what): new version installed"
        Check ((Get-TocVersion (Join $bk 'MyAddon')) -eq '## Version: old') "$($case.what): old version kept in the backup"
        Check (-not (Test-Path -LiteralPath (Join $ap 'MyAddon' 'MyAddon'))) "$($case.what): not nested inside the old folder"
    }
    $gone = Join $box 'no WoW here' 'AddOns'
    $a = [pscustomobject]@{ name = 'MyAddon'; source = 'github'; folder = 'MyAddon'; hold = $false }
    $msg = Get-Failure { Install-Addon ([pscustomobject]@{ addonsPath = $gone; flavor = 'forever'; addons = @($a) }) $a $latest (New-WorkFolder) (Join $box 'backups' 'gone') }
    Check ($msg -ne '' -and -not (Test-Path -LiteralPath $gone)) 'missing AddOns folder: install refuses and creates nothing'

    # [ ] in a path: PowerShell reads them as wildcards unless -LiteralPath is used
    $sq = Join $box 'Games [SSD]' 'AddOns'
    New-Toc (Join-Path $sq 'MyAddon') '## Version: old'
    $a = [pscustomobject]@{ name = 'MyAddon'; source = 'github'; folder = 'MyAddon'; hold = $false }
    $cf = [pscustomobject]@{ addonsPath = $sq; flavor = 'forever'; addons = @($a) }
    try { Install-Addon $cf $a $latest (New-WorkFolder) (Join $box 'backups' 'sq') | Out-Null } catch { "      (it threw: $($_.Exception.Message))" }   # judged by what it left behind, below
    $ok = (-not (Test-Path -LiteralPath (Join $sq 'MyAddon' 'MyAddon'))) -and ((Get-Content -LiteralPath (Join $sq 'MyAddon' 'MyAddon.toc')) -match 'new')
    Check $ok 'AddOns path with [ ] in it updates normally (new version in place, not nested inside the old folder)'
    Check ((Get-Content -LiteralPath (Join $box 'backups' 'sq' 'MyAddon' 'MyAddon.toc') -ErrorAction SilentlyContinue) -match 'old') 'AddOns path with [ ] in it: old version kept in the backup'
    # a release folder with [ ] in its name is read as a pattern too, so it can catch a different addon's folder
    $wild = Join $box 'Wild' 'AddOns'
    New-Toc (Join-Path $wild 'MyAddon') '## Version: someone else'
    $wzip = Join $box 'wild.zip'; New-Zip $wzip '[MX]yAddon/[MX]yAddon.toc'
    $a = [pscustomobject]@{ name = 'Odd'; source = 'github'; folder = '[MX]yAddon'; hold = $false }
    $cf = [pscustomobject]@{ addonsPath = $wild; flavor = 'forever'; addons = @($a) }
    try { Install-Addon $cf $a @{ version = 'w1'; url = (Get-Url $wzip); file = 'wild.zip' } (New-WorkFolder) (Join $box 'backups' 'wild') | Out-Null } catch { "      (it threw: $($_.Exception.Message))" }
    Check ((Get-Content -LiteralPath (Join $wild 'MyAddon' 'MyAddon.toc') -ErrorAction SilentlyContinue) -match 'someone else') 'a release folder named "[MX]yAddon" does not touch the separate MyAddon folder'
    Check ((Get-Content -LiteralPath (Join $wild '[MX]yAddon' '[MX]yAddon.toc') -ErrorAction SilentlyContinue) -match 'new') 'the "[MX]yAddon" folder itself is installed'
    $sqApp = Join $box 'Updater [copy]'
    New-Item -ItemType Directory $sqApp | Out-Null
    $saved = $ConfigPath; $script:ConfigPath = Join-Path $sqApp 'addons.json'
    $msg = Get-Failure { Read-Config }
    $script:ConfigPath = $saved
    Check ($msg -eq '') "updater unzipped into a folder with [ ] in its name: Read-Config works on first run ($msg)"
    # ...and updating itself there: the new files land in that folder, the player's own files stay
    Set-Content -LiteralPath (Join-Path $sqApp 'VERSION') '1.0.0'
    Set-Content -LiteralPath (Join-Path $sqApp 'addons.json') '{"addons":[{"name":"Mine"}]}'
    $appZip = Join $box 'app-release.zip'; New-Zip $appZip 'owner-repo-abc/UpdaterCore.ps1', 'owner-repo-abc/VERSION', 'owner-repo-abc/art/icon.png'
    $msg = Get-Failure { Install-AppUpdate @{ version = '9.9.9'; url = 'h'; zip = (Get-Url $appZip) } $sqApp }
    Check ($msg -eq '' -and (Get-Content -LiteralPath (Join-Path $sqApp 'VERSION')) -match 'new' -and (Test-Path -LiteralPath (Join $sqApp 'art' 'icon.png'))) "updater in a folder with [ ] in its name updates itself ($msg)"
    Check ((Get-Content -LiteralPath (Join-Path $sqApp 'addons.json') -Raw) -match 'Mine') 'self-update there leaves addons.json alone'
    New-Item -ItemType Directory (Join-Path $sqApp '.git') | Out-Null
    Check ((Get-Failure { Install-AppUpdate @{ version = '9.9.9'; url = 'h'; zip = (Get-Url $appZip) } $sqApp }) -like '*git*') 'a git clone in a folder with [ ] is still spotted, and the zip is not copied over it'

    # ---------- zip path-traversal guard ----------
    $n = 0
    function Test-Zip([string[]]$entries) { $script:n++; $p = Join-Path $box "guard$script:n.zip"; New-Zip $p $entries; Get-Failure { Assert-SafeZip $p } }
    foreach ($e in '../evil.txt', '..\evil.txt', 'Addon/../../evil.txt', 'Addon\..\..\evil.txt', 'Addon/..', '..',
                   '/etc/evil', '\Windows\evil.dll', 'C:\Windows\evil.dll', 'c:evil.txt', 'C:/evil.txt', '\\server\share\evil.txt', 'Addon/./../../evil.txt') {
        Check ((Test-Zip 'Addon/Addon.toc', $e) -like 'download has an unsafe file path:*') "zip guard refuses '$e'"
    }
    foreach ($e in 'Addon/..hidden.lua', 'Addon/a..b/x.lua', 'Addon/x...lua', 'Addon/.../x.lua', 'Addon/Libs/', 'Addon/sub dir/file name.lua') {
        Check ((Test-Zip 'Addon/Addon.toc', $e) -eq '') "zip guard allows '$e'"
    }
    # --- state.json damaged (power cut mid-save): start blank instead of refusing to open
    foreach ($t in '{ "Mine": "1.', '', 'null') {
        Set-Content -LiteralPath $StatePath $t; $got = $null
        $msg = Get-Failure { $script:got = Read-State }
        Check ($msg -eq '' -and $script:got -is [hashtable] -and $script:got.Count -eq 0) "damaged state.json ('$t') reads as blank ($msg)"
    }
    Set-Content -LiteralPath $StatePath '{ "Mine": "1.2" }'
    Check ((Read-State)['Mine'] -eq '1.2') 'a good state.json still reads'
    Remove-Item -LiteralPath $StatePath
    $bad = Join $box 'traversal.zip'; New-Zip $bad 'Addon/Addon.toc', '../escaped.txt'
    $msg = Get-Failure { Expand-Release @{ version = 'bad'; url = (Get-Url $bad); file = 'bad.zip' } (New-WorkFolder) }
    Check ($msg -like 'download has an unsafe file path:*') 'Expand-Release runs the guard before unpacking'
    Check (-not (Get-ChildItem -LiteralPath (Join-Path $box 'temp dir') -Recurse -Filter 'escaped.txt')) 'nothing from the bad zip was unpacked'

    # ---------- failed updates, undo and missing addons ----------
    # An unzip that stops halfway (two entries with one name): the half must not pass for ready next time.
    $half = Join $box 'half.zip'; New-Zip $half 'Addon/Addon.toc', 'Addon/Addon.toc', 'Addon/Late.lua'
    $l = @{ version = 'half'; url = (Get-Url $half); file = 'half.zip' }; $work = New-WorkFolder
    Check ((Get-Failure { Expand-Release $l $work }) -ne '') 'an unzip that fails halfway is an error'
    Check (-not (Get-ChildItem -LiteralPath $work -Directory)) 'and leaves no half-unpacked folder behind'
    Check ((Get-Failure { Expand-Release $l $work }) -ne '') 'so the second try fails too instead of using the half'

    # A file in use, on any system: renames FROM the folders matching $script:stuck fail, as Windows does when a file inside is open.
    # $script:noRoom: renames between those two fail once the folder was set aside (the other drive went full or away).
    $script:MoveTries = 2; $script:stuck = ''; $script:noRoom = ''
    function Rename-Folder($from, $to) {
        if ($script:stuck -and $from -match $script:stuck) { throw [IO.IOException]'The file is in use.' }
        if ($script:noRoom -and $to -match $script:noRoom) { throw [IO.IOException]'The disk is full.' }
        [IO.Directory]::Move($from, $to)
    }
    function Ver($dir, $name) { (Get-TocVersion (Join-Path $dir $name)) -replace '^## Version: ' }
    $ap = Join $box 'WoW3' 'AddOns'; $sep = '[\\/]'
    foreach ($f in 'TwoA', 'TwoB') { New-Toc (Join $ap $f) '## Version: old' }
    $a = [pscustomobject]@{ name = 'Two'; source = 'github'; folder = 'TwoA'; folders = @('TwoA', 'TwoB'); hold = $false }
    $cf = [pscustomobject]@{ addonsPath = $ap; flavor = 'forever'; addons = @($a) }
    $two = Join $box 'two.zip'; New-Zip $two 'TwoA/TwoA.toc', 'TwoB/TwoB.toc'
    $l = @{ version = '2'; url = (Get-Url $two); file = 'two.zip' }; $work = New-WorkFolder
    New-Item -ItemType Directory $BackupRoot -Force | Out-Null
    $b1 = Join $BackupRoot '2026-01-01_000000'
    $script:stuck = "AddOns${sep}TwoB$"   # the old TwoB can't be moved out
    Check ((Get-Failure { Install-Addon $cf $a $l $work $b1 }) -like "TwoB couldn't be moved*open in another program*in use*Your old version is still installed.") 'a file in use: the update fails and says why'
    Check ((Ver $ap 'TwoA') -eq 'old' -and (Ver $ap 'TwoB') -eq 'old') 'both folders keep the old version'
    Check (-not (Test-Path -LiteralPath $b1)) 'a failed update leaves no empty backup behind'
    $script:stuck = ''
    Install-Addon $cf $a $l $work $b1 | Out-Null
    Check ((Ver $ap 'TwoA') -eq 'new' -and (Ver $ap 'TwoB') -eq 'new') 'trying again in the same session installs every folder'
    Check ((Ver $b1 'TwoA') -eq 'old' -and (Ver $b1 'TwoB') -eq 'old') 'and backs up every old one'

    foreach ($case in @(@{ what = 'the current folder is in use'; stuck = "AddOns${sep}TwoB$" }, @{ what = "the old folder can't go in"; stuck = "000000${sep}TwoB$" })) {
        $script:stuck = $case.stuck
        $msg = Get-Failure { Restore-LastBackup $cf }
        Check ($msg -like '*in use*Nothing was changed*') "undo when $($case.what): says so"
        Check ((Ver $ap 'TwoA') -eq 'new' -and (Ver $ap 'TwoB') -eq 'new') "undo when $($case.what): the current version stays"
        Check ((Ver $b1 'TwoA') -eq 'old' -and (Ver $b1 'TwoB') -eq 'old' -and -not $a.hold) "undo when $($case.what): the backup stays"
        Check (-not (Get-ChildItem -LiteralPath $app -Filter 'undo-*') -and -not (Get-ChildItem -LiteralPath $ap -Force -Filter '.gsu-*')) "undo when $($case.what): no leftovers"
    }
    $script:stuck = ''
    $names = @(Restore-LastBackup $cf)
    Check ($names.Count -eq 2 -and (Ver $ap 'TwoA') -eq 'old' -and (Ver $ap 'TwoB') -eq 'old' -and $a.hold) 'undo then works, and switches updates off'
    Check (-not (Test-Path -LiteralPath $b1) -and -not (Get-ChildItem -LiteralPath $app -Filter 'undo-*') -and -not (Get-ChildItem -LiteralPath $ap -Force -Filter '.gsu-*')) 'the used backup and the set-aside copy are gone'

    # Uninstalled by hand: shown as missing, never put back by an update.
    function Get-Latest($config, $addon) { $l }
    $a.hold = $false
    Check ((Get-AddonStatus $cf $a @{ Two = '1' } $work).status -eq 'update') 'an addon that is there is offered its update'
    Remove-Item -LiteralPath (Join $ap 'TwoA') -Recurse
    Check ((Get-AddonStatus $cf $a @{ Two = '1' } $work).status -eq 'update') 'one of its two folders left: still offered (the update repairs it)'
    Remove-Item -LiteralPath (Join $ap 'TwoB') -Recurse
    foreach ($s in @{ Two = '1' }, @{ Two = '2' }) { Check ((Get-AddonStatus $cf $a $s $work).status -eq 'missing') "all its folders gone, remembered version '$($s.Two)': missing" }
    Check ((Get-AddonStatus $cf $a @{} $work).status -eq 'update') 'nothing remembered (a new AddOns folder was picked): offered again'
    $link = [pscustomobject]@{ name = 'Two'; source = 'github'; folder = 'two-repo'; hold = $false }
    Check ((Get-AddonStatus $cf $link @{} $work).status -eq 'update') 'an addon just added by link, never installed: still offered'
    Check ((Get-AddonStatus $cf $link @{ Two = '1' } $work).status -eq 'missing') 'added by link, installed before, now gone: missing'
    New-Toc (Join $ap 'TwoB') '## Version: nover'
    Check ((Get-AddonStatus $cf $link @{ Two = '2' } $work).status -eq 'current') "added by link under a repo name that isn't its folder name: not called missing"
    # an addon whose .toc has no Version line, just added by link: nothing to compare, but it isn't there, so it needs installing
    $nv = Join $box 'noversion.zip'; New-Toc (Join $box 'nv' 'NoVer') '## Title: NoVer'; [IO.Compression.ZipFile]::CreateFromDirectory((Join $box 'nv'), $nv)
    $was = $l; $l = @{ version = '1'; url = (Get-Url $nv); file = 'noversion.zip' }
    $link = [pscustomobject]@{ name = 'NoVer'; source = 'github'; folder = 'NoVer'; hold = $false }
    Check ((Get-AddonStatus $cf $link @{} $work).status -eq 'update') 'added by link, no version in its .toc, never installed: offered, not "up to date"'
    # really installed, then checked again: with the version remembered, with it forgotten, and when a newer one is out
    $cf.addons = @($cf.addons) + $link
    Install-Addon $cf $link $l $work (Join $BackupRoot 'nover') | Out-Null
    foreach ($s in @{ NoVer = '1' }, @{}) { Check ((Get-AddonStatus $cf $link $s $work).status -eq 'current') "no version in its .toc, just installed (remembered: '$($s.NoVer)'): not offered again" }
    Check ((Get-AddonStatus $cf $link @{ NoVer = '0' } $work).status -eq 'update') 'no version in its .toc, a newer release is out: offered'
    $cf.addons = @($cf.addons | Where-Object { $_.name -ne 'NoVer' }); Remove-Folder (Join $ap 'NoVer')
    New-Toc (Join $ap 'NoVer') '## Title: x'
    Check ((Get-AddonStatus $cf $link @{} $work).status -eq 'current') 'the same addon already installed: up to date'
    Remove-Folder (Join $ap 'NoVer'); $l = $was
    # ---------- moving folders: all or nothing ----------
    $mv = Join $box 'move [x]'; New-Item -ItemType Directory (Join $mv 'far') | Out-Null
    function New-Tree($dir) {
        New-Toc $dir '## Version: old'
        New-Item -ItemType Directory (Join $dir 'Libs [1]' 'empty') | Out-Null
        [IO.File]::WriteAllText((Join $dir 'Libs [1]' 'read only.lua'), 'ro'); (Get-Item -LiteralPath (Join $dir 'Libs [1]' 'read only.lua')).IsReadOnly = $true
        [IO.File]::WriteAllText((Join $dir '.hidden'), 'h')
    }
    function Sides($dir) { @(Get-ChildItem -LiteralPath $dir -Force -Filter '.gsu-*') }
    foreach ($copy in $false, $true) {
        $script:AlwaysCopy = $copy; $how = if ($copy) { 'other drive' } else { 'same drive' }
        $from = Join $mv 'Addon [a]'; $to = Join $mv 'far' 'Addon [a]'
        New-Tree $from; $tree = @(Get-FolderTree $from) -join '|'
        Check ($tree -like '*read only.lua 2*' -and $tree -like '*.hidden 1*' -and $tree -like '*empty/*') "$how`: the comparison sees read-only, hidden and empty items"
        $script:stuck = 'Addon \[a\]$'
        $msg = Get-Failure { Move-Folder $from $to }
        Check ($msg -like '*Close WoW*' -and (@(Get-FolderTree $from) -join '|') -eq $tree -and -not (Test-Path -LiteralPath $to) -and -not (Sides $mv) -and -not (Sides (Join $mv 'far'))) "$how`: a file in use changes nothing"
        $script:stuck = ''
        Move-Folder $from $to
        Check ((@(Get-FolderTree $to) -join '|') -eq $tree -and -not (Test-Path -LiteralPath $from) -and -not (Sides $mv) -and -not (Sides (Join $mv 'far'))) "$how`: the whole folder arrives, nothing left behind"
        New-Tree $from
        Check ((Get-Failure { Move-Folder $from $to }) -like '*already there*' -and (@(Get-FolderTree $from) -join '|') -eq $tree) "$how`: never moves onto or into a folder that exists"
        Remove-Folder $to
        Check (-not (Test-Path -LiteralPath $to) -and -not (Sides (Join $mv 'far'))) "$how`: Remove-Folder deletes read-only files too"
        Push-Location -LiteralPath $mv
        try { Move-Folder 'Addon [a]' (Join-Path 'far' 'Addon [a]') } finally { Pop-Location }
        Check ((@(Get-FolderTree $to) -join '|') -eq $tree) "$how`: relative paths follow PowerShell's current folder"
        Remove-Folder $to
    }
    # the copy fails, or comes out short, after the folder stepped aside
    New-Tree $from
    $script:noRoom = 'far.*Addon'
    $msg = Get-Failure { Move-Folder $from $to }
    Check ($msg -like '*disk is full*' -and (@(Get-FolderTree $from) -join '|') -eq $tree -and -not (Get-ChildItem -LiteralPath (Join $mv 'far') -Force) -and -not (Sides $mv)) 'other drive: a copy that fails at the end is cleaned up and the original goes back'
    $script:noRoom = ''
    $realCopy = ${function:Copy-FolderTree}
    function Copy-FolderTree($from, $to) { [void][IO.Directory]::CreateDirectory($to); [IO.File]::WriteAllText((Join-Path $to 'Addon [a].toc'), 'x') }
    $msg = Get-Failure { Move-Folder $from $to }
    ${function:Copy-FolderTree} = $realCopy
    Check ($msg -like '*different from the original*' -and (@(Get-FolderTree $from) -join '|') -eq $tree -and -not (Get-ChildItem -LiteralPath (Join $mv 'far') -Force)) 'other drive: a short copy is noticed, never kept'
    # the old folder can't be renamed for deleting after a good copy: still a success, tidied up later
    $script:stuck = '\.gsu-k'
    $msg = Get-Failure { Move-Folder $from $to }
    Check ($msg -eq '' -and (@(Get-FolderTree $to) -join '|') -eq $tree) "other drive: an old folder that can't be deleted doesn't fail the move"
    $script:stuck = ''; $script:AlwaysCopy = $false
    New-Toc $from '## Version: other'; Repair-Leftovers $mv
    Check (-not (Sides $mv) -and (Ver $mv 'Addon [a]') -eq 'other') 'its leftover is deleted later when the addon is there'
    Remove-Folder $from
    New-Toc (Join $mv '.gsu-k999999-abc123~Cut') '## Version: cut'; New-Toc (Join $mv '.gsu-d999999-abc123') 'junk'
    Repair-Leftovers $mv
    Check ((Get-Content -LiteralPath (Join $mv 'Cut' '.gsu-k999999-abc123~Cut.toc')) -match 'cut' -and -not (Sides $mv)) 'cut off halfway (power cut): the folder gets its name back, junk is deleted'
    if ((Test-Path '/dev/shm') -and -not $onWindows) {   # a real second drive
        $shm = Join-Path '/dev/shm' ('gsu-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $shm | Out-Null
        try {
            Remove-Folder $from; New-Tree $from; Remove-Folder $to
            Move-Folder $from (Join $shm 'Addon [a]')
            Check ((@(Get-FolderTree (Join $shm 'Addon [a]')) -join '|') -eq $tree -and -not (Test-Path -LiteralPath $from) -and -not (Sides $mv) -and -not (Sides $shm)) 'a real other drive: moved whole'
            $script:noRoom = [regex]::Escape($mv) + '.*far'
            $msg = Get-Failure { Move-Folder (Join $shm 'Addon [a]') $to }
            $script:noRoom = ''
            Check ($msg -like '*disk is full*' -and (@(Get-FolderTree (Join $shm 'Addon [a]')) -join '|') -eq $tree -and -not (Test-Path -LiteralPath $to) -and -not (Sides $shm)) 'a real other drive: a failed move back leaves it whole there'
        } finally { Remove-Item -LiteralPath $shm -Recurse -Force }
    }

    # ---------- update and undo, every place a file can be open, both kinds of move ----------
    $a = [pscustomobject]@{ name = 'Two'; source = 'github'; folder = 'TwoA'; folders = @('TwoA', 'TwoB', 'TwoOld'); hold = $false }
    foreach ($copy in $false, $true) {
        $script:AlwaysCopy = $copy; $how = if ($copy) { 'other drive' } else { 'same drive' }
        $ap = Join $box "WoW4 $how" 'AddOns'; $cf = [pscustomobject]@{ addonsPath = $ap; flavor = 'forever'; addons = @($a) }
        $a.folders = @('TwoA', 'TwoB', 'TwoOld'); $a.hold = $false
        foreach ($f in 'TwoA', 'TwoB', 'TwoOld') { New-Toc (Join $ap $f) '## Version: old' }
        $work = New-WorkFolder; $bk = Join $BackupRoot '2026-02-01_000000'
        $all = { param($dir) (@('TwoA', 'TwoB', 'TwoOld' | ForEach-Object { if (Test-Path -LiteralPath (Join $dir $_)) { Ver $dir $_ } else { '-' } }) -join ',') }
        # the last two: the new TwoA / TwoB can't leave the unpacked download (so for TwoB, TwoA was already in)
        foreach ($at in "AddOns${sep}TwoA$", "AddOns${sep}TwoB$", "AddOns${sep}TwoOld$", "~two${sep}TwoA$", "~two${sep}TwoB$") {
            $script:stuck = $at
            $msg = Get-Failure { Install-Addon $cf $a $l $work $bk }
            $script:stuck = ''
            Check ($msg -like '*Your old version is still installed.' -and (& $all $ap) -eq 'old,old,old' -and -not (Test-Path -LiteralPath $bk) -and -not (Sides $ap)) "$how, update with '$at' in use: all old, no backup left"
        }
        Install-Addon $cf $a $l $work $bk | Out-Null
        Check ((& $all $ap) -eq 'new,new,-' -and (& $all $bk) -eq 'old,old,old') "$how, update tried again: all new, whole backup"
        foreach ($at in "AddOns${sep}TwoA$", "AddOns${sep}TwoB$", "000000${sep}TwoA$", "000000${sep}TwoB$", "000000${sep}TwoOld$") {
            $script:stuck = $at
            $msg = Get-Failure { Restore-LastBackup $cf }
            $script:stuck = ''
            Check ($msg -like '*Nothing was changed and your backup is still there.' -and (& $all $ap) -eq 'new,new,-' -and (& $all $bk) -eq 'old,old,old' -and -not (Sides $ap) -and -not (Sides $bk) -and -not $a.hold) "$how, undo with '$at' in use: all new, backup whole"
        }
        Check (@(Restore-LastBackup $cf).Count -eq 3 -and (& $all $ap) -eq 'old,old,old' -and -not (Test-Path -LiteralPath $bk) -and -not (Sides $ap)) "$how, undo tried again: all old"
    }
    $script:AlwaysCopy = $false

    # A new folder that gets stuck after going in: the message says so, the rest goes back, and Undo finishes the job.
    $a.folders = @('TwoA', 'TwoB'); $a.hold = $false; Remove-Folder (Join $ap 'TwoOld'); $work = New-WorkFolder
    $script:realMove = ${function:Move-Folder}
    function Move-Folder($from, $to) {
        if ($script:trap -and $from -match "~two${sep}TwoB$") { throw 'No room.' }
        if ($script:trap -and $from -match "AddOns${sep}TwoA$" -and (Ver (Split-Path $from -Parent) 'TwoA') -eq 'new') { throw 'In use.' }
        & $script:realMove $from $to
    }
    $script:trap = $true
    $msg = Get-Failure { Install-Addon $cf $a $l $work $bk }
    ${function:Move-Folder} = $script:realMove; $script:trap = $false
    Check ($msg -like "No room.*couldn't be put back: TwoA. Their old version is safe in $bk.*Check for updates*" -and (Ver $bk 'TwoA') -eq 'old' -and (Ver $ap 'TwoB') -eq 'old') "a new folder that can't come out again: the message names it and where the old one is"
    New-Toc (Join $BackupRoot '2026-01-31_000000' 'TwoA') '## Version: older'
    Check ((@(Restore-LastBackup $cf) -join ',') -eq 'TwoA' -and (Ver $ap 'TwoA') -eq 'old' -and (Ver $ap 'TwoB') -eq 'old' -and -not (Test-Path -LiteralPath $bk)) 'and Undo then finishes putting the old version back, without undoing the update before it too'
    Remove-Folder (Join $BackupRoot '2026-01-31_000000')
    $a.hold = $false
    Check ((@(Install-Addon $cf $a $l $work $bk) -join ',') -eq 'TwoA,TwoB' -and (Ver $ap 'TwoA') -eq 'new' -and (Ver $ap 'TwoB') -eq 'new') 'the next update in the same session installs every folder, not just those still unpacked'
    Restore-LastBackup $cf | Out-Null

    # Two addons sharing a folder in one update: the backup keeps the version from before the update.
    $a.hold = $false; $work = New-WorkFolder
    Install-Addon $cf $a $l $work $bk | Out-Null
    Install-Addon $cf $a $l (New-WorkFolder) $bk | Out-Null
    Check ((Ver $bk 'TwoA') -eq 'old' -and (Ver $ap 'TwoA') -eq 'new') 'the same folder updated twice in one go: the first old version stays in the backup'

    # Bad backups (older versions could leave them) are never swapped in and never push out good ones.
    New-Item -ItemType Directory (Join $BackupRoot '2026-03-01_000000' 'TwoA'), (Join $BackupRoot '2026-03-02_000000') | Out-Null
    $half = Join $BackupRoot '2026-03-03_000000'
    New-Item -ItemType Directory (Join $half 'TwoA') | Out-Null; Set-Content -LiteralPath (Join $half 'TwoA' 'only.lua') 'x'; New-Toc (Join $half 'TwoB') '## Version: older'
    $msg = Get-Failure { Restore-LastBackup $cf }
    Check ($msg -like "*missing files for TwoA,*nothing was changed*move the folder $half somewhere else*" -and (Ver $ap 'TwoA') -eq 'new' -and (Ver $ap 'TwoB') -eq 'new') 'undo refuses a backup with files missing, and says which'
    Remove-Folder $half
    New-Item -ItemType Directory (Join $half 'TwoA') | Out-Null; New-Toc (Join $half 'TwoB') '## Version: older'
    Check ((Get-Failure { Restore-LastBackup $cf }) -like '*missing files for TwoA,*') 'undo refuses a backup with an empty folder next to a good one'
    foreach ($d in '2026-01-05_000000', '2026-01-06_000000', '2026-01-07_000000') { New-Toc (Join $BackupRoot $d 'TwoA') '## Version: older' }
    Remove-OldBackups
    Check (((Get-ChildItem -LiteralPath $BackupRoot -Directory | Sort-Object Name).Name -join ' ') -eq '2026-01-06_000000 2026-01-07_000000 2026-02-01_000000 2026-03-03_000000') 'tidying backups keeps the last 3 good ones and deletes empty ones'
    Remove-Folder $half
    New-Item -ItemType Directory (Join $BackupRoot '2026-03-04_000000' 'TwoA') | Out-Null
    $names = @(Restore-LastBackup $cf)
    Check ($names.Count -eq 2 -and (Ver $ap 'TwoA') -eq 'old') 'undo skips an empty backup and uses the last real one'

    # Cut off halfway while the only copy has a side name: not "missing", put back by the next check.
    [IO.Directory]::Move((Join $ap 'TwoA'), (Join $ap '.gsu-k999999-abc123~TwoA')); Remove-Folder (Join $ap 'TwoB')
    Check ((Get-AddonStatus $cf $a @{ Two = '1' } $work).status -eq 'update' -and (Ver $ap 'TwoA') -eq 'old') 'an addon left under a side name by a crash is put back, not called missing'
    New-Toc (Join $ap '.gsu-d999999-abc123') "## Version: junk`n## X-Curse-Project-ID: 77"
    function Get-WowiForeverMap { @{} }
    Check (-not (Find-NewAddons $cf) -and -not (Find-CurseforgeFolder $cf 77).folder) 'Find my addons ignores side names'

    # ---------- cut off for good: the updater is killed at every step ----------
    # A second PowerShell does the work and kills itself at step N (just before every rename, copy, delete, note and save),
    # for N = 1, 2, 3... until it gets through. After the next check the addon must be whole.
    Set-Content -LiteralPath (Join $app 'kill.ps1') @'
param($ap, $what, [int]$n, [int]$copy, $url, $bk)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpdaterCore.ps1')
$script:AlwaysCopy = [bool]$copy; $script:left = $n
function Step { if (--$script:left -eq 0) { [Diagnostics.Process]::GetCurrentProcess().Kill(); Start-Sleep 60 } }
foreach ($f in 'Rename-Folder', 'Copy-FolderTree', 'Remove-Folder', 'New-Note', 'Close-Note', 'Save-Config', 'Save-State') {
    Set-Item "function:Real-$f" (Get-Item "function:$f").ScriptBlock
    Set-Item "function:$f" ([scriptblock]::Create("Step; Real-$f @args"))
}
$cf = Read-Config; $cf.addonsPath = $ap; $a = $cf.addons[0]; $work = New-WorkFolder
function Get-Latest { @{ version = '2'; url = $url; file = 'kill.zip' } }
if ($what -eq 'update') { Install-Addon $cf $a (Get-Latest) $work $bk | Out-Null }
if ($what -eq 'undo')   { Restore-LastBackup $cf | Out-Null }
if ($what -eq 'check')  { Get-AddonStatus $cf $a (Read-State) $work | Out-Null }
'@
    $kz = Join $box 'kill.zip'; New-Zip $kz 'TwoA/TwoA.toc', 'TwoA/Libs/x.lua', 'TwoB/TwoB.toc', 'TwoNew/TwoNew.toc'
    $l = @{ version = '2'; url = (Get-Url $kz); file = 'kill.zip' }
    $exe = (Get-Process -Id $PID).Path; $bk = Join $BackupRoot '2026-05-01_000000'
    # The version of all four folders, e.g. old,old,old,- ; side names, notes and half folders show up as extra text.
    function Whole($dir) {
        $v = @('TwoA', 'TwoB', 'TwoOld', 'TwoNew' | ForEach-Object { if (Test-Path -LiteralPath (Join $dir $_)) { Ver $dir $_ } else { '-' } }) -join ','
        if ((Test-Path -LiteralPath (Join $dir 'TwoA')) -and -not (Test-Path -LiteralPath (Join $dir 'TwoA' 'Libs' 'x.lua'))) { $v += ' TwoA is half' }
        "$v$(@(Get-ChildItem -LiteralPath $dir -Force | Where-Object { $_.Name -notin 'TwoA', 'TwoB', 'TwoOld', 'TwoNew', 'addons-folder.txt', 'added-folders.txt' } | ForEach-Object { " +$($_.Name)" }))"
    }
    function Start-Fresh($what) {
        Get-ChildItem -LiteralPath $BackupRoot -Force | Remove-Item -Recurse -Force
        $script:ap = Join $box ('kill ' + [guid]::NewGuid().ToString('N')) 'AddOns'
        foreach ($f in 'TwoA', 'TwoB', 'TwoOld') { New-Toc (Join $ap $f) '## Version: old' }
        New-Item -ItemType Directory (Join $ap 'TwoA' 'Libs') | Out-Null; Set-Content -LiteralPath (Join $ap 'TwoA' 'Libs' 'x.lua') 'x'
        $script:a = [pscustomobject]@{ name = 'Two'; source = 'github'; folder = 'TwoA'; folders = @('TwoA', 'TwoB', 'TwoOld'); hold = $false }
        $script:cf = [pscustomobject]@{ addonsPath = $ap; flavor = 'forever'; addons = @($a) }
        if ($what -eq 'shared') { New-Toc (Join $bk 'TwoA') '## Version: older' }   # another addon in this update already replaced TwoA
        $script:work = New-WorkFolder
        if ($what -eq 'undo') { Install-Addon $cf $a $l $work $bk | Out-Null }
        Save-Config $cf; Save-State @{ Two = $(if ($what -eq 'undo') { '2' } else { '1' }) }
    }
    function Invoke-Killed($what, $n, $copy) {   # True when it was killed, False when it got to the end
        $p = Start-Process $exe "-NoProfile -ExecutionPolicy Bypass -File `"$(Join $app 'kill.ps1')`" `"$ap`" $what $n $([int]$copy) `"$($l.url)`" `"$bk`"" -NoNewWindow -Wait -PassThru
        $p.ExitCode -ne 0
    }
    $oldSet = 'old,old,old,-'; $newSet = 'new,new,-,new'
    foreach ($case in 'update', 'undo', 'shared' | ForEach-Object { $k = $_; $false, $true | ForEach-Object { @{ what = $k; copy = $_ } } }) {
        if ($case.what -eq 'shared' -and $case.copy) { continue }
        $bad = @(); $seen = @{}
        for ($n = 1; $n -lt 200; $n++) {
            Start-Fresh $case.what
            $killed = Invoke-Killed $(if ($case.what -eq 'undo') { 'undo' } else { 'update' }) $n $case.copy
            if (-not $killed) { break }
            $st = Read-State; $script:cf = Read-Config; $cf.addonsPath = $ap; $a = $cf.addons[0]
            $s = Get-AddonStatus $cf $a $st $work
            $now = Whole $ap; $seen[$now] = 1
            $ok = if ($case.what -eq 'undo') { ($now -eq 'old,old,old,new' -and $a.hold -and -not $st.Two) -or ($now -eq $newSet -and (Whole $bk) -eq $oldSet) }
                else { $now -eq $newSet -or ($now -eq $oldSet -and $s.status -eq 'update') }
            if (@(Get-ChildItem -LiteralPath $BackupRoot -Recurse -Force -Filter 'unfinished-*')) { $ok = $false }
            if ($case.what -ne 'undo' -and $now -eq $newSet -and $s.status -ne 'current') { $ok = $false }   # not offered again under the old version
            if ($case.what -eq 'shared' -and (Ver $bk 'TwoA') -ne 'older') { $ok = $false }
            if (-not $ok) { $bad += "step $n`: $now, $($s.status)" }
            if ($now -eq $oldSet) {   # and the update can simply be done again
                Install-Addon $cf $a $l $work (Join $BackupRoot '2026-05-02_000000') | Out-Null
                if ((Whole $ap) -ne $newSet) { $bad += "step $n, updated again: $(Whole $ap)" }
            }
        }
        Check (-not $bad -and $n -gt 5 -and $n -lt 200 -and $seen.Count -eq 2) "killed at each of $($n - 1) steps ($($case.what)$(if ($case.copy) { ', other drive' })): whole after the next check $($bad -join '; ')"
    }
    # and killed again while the next check is putting it right
    foreach ($what in 'update', 'undo') {
        $bad = @()
        for ($n = 1; $n -lt 200; $n++) {
            Start-Fresh $what; [void](Invoke-Killed $what $(if ($what -eq 'undo') { 5 } else { 6 }) $false)   # one folder in, one still out
            if ((Whole $ap) -notmatch '^(old,-|new,-)') { $bad += "not cut off halfway: $(Whole $ap)" }
            $script:killed = Invoke-Killed 'check' $n $false
            $script:cf = Read-Config; $cf.addonsPath = $ap; $a = $cf.addons[0]
            [void](Get-AddonStatus $cf $a (Read-State) $work)
            $now = Whole $ap
            if ($now -ne $(if ($what -eq 'undo') { 'old,old,old,new' } else { $oldSet }) -or (Get-ChildItem -LiteralPath $BackupRoot -Recurse -Force -Filter 'unfinished-*')) { $bad += "step $n`: $now" }
            if (-not $killed) { break }
        }
        Check (-not $bad -and $n -gt 5 -and $n -lt 200) "killed $what, then killed at each of $($n - 1) steps of putting it right: whole after the check after that $($bad -join '; ')"
    }

    # What the next check does with a cut-off update when something is in its way.
    function Get-Latest($config, $addon) { $l }
    $script:trap = $true
    function Move-Folder($from, $to) { if ($script:trap -and $from -match "~kill${sep}TwoB$") { throw 'cut' }; if ($script:trap -and $script:cut) { throw 'cut' }; & $script:realMove $from $to; if ($to -match "AddOns${sep}TwoA$") { $script:cut = $true } }
    function New-Cut { $script:cut = $false; $script:trap = $true; Start-Fresh 'update'; [void](Get-Failure { Install-Addon $cf $a $l $work $bk }); $script:trap = $false }
    New-Cut
    Check ((Whole $ap) -eq 'new,-,-,-' -and (Whole $bk) -like 'old,old,old,- +unfinished-*') '(a cut-off update: one new folder in, the old ones in the backup)'
    foreach ($d in '2026-06-01', '2026-06-02', '2026-06-03', '2026-06-04') { New-Toc (Join $BackupRoot $d 'Other') '## Version: x' }
    Remove-OldBackups
    Check ((Whole $bk) -like 'old,old,old,- +unfinished-*' -and @(Get-ChildItem -LiteralPath $BackupRoot).Count -eq 4) 'tidying backups never deletes an unfinished one'
    $script:stuck = "AddOns${sep}TwoA$"
    $s = Get-AddonStatus $cf $a @{ Two = '1' } $work
    Check ($s.status -eq 'error' -and $s.message -like '*Close WoW*check again*' -and (Whole $ap) -eq 'new,-,-,-' -and (Whole $bk) -like 'old,old,old,- +unfinished-*') 'a file open during the check: everything is left alone, and the addon says so'
    Check ((Get-Failure { Install-Addon $cf $a $l $work (New-BackupPath) }) -like '*cut off*Close WoW*' -and (Get-Failure { Restore-LastBackup $cf }) -like '*cut off*Close WoW*') 'and neither an update nor Undo goes over it'
    Check ((Get-AddonStatus $cf ([pscustomobject]@{ name = 'Else'; folder = 'Else' }) @{} $work).message -notlike '*cut off*') 'while other addons carry on'
    $script:stuck = ''
    $held = [IO.File]::Open((Get-Notes $bk).FullName, 'Open', 'ReadWrite', 'None')
    $s = Get-AddonStatus $cf $a @{ Two = '1' } $work
    Check ($s.message -like '*Another updater window*' -and (Whole $ap) -eq 'new,-,-,-') 'another updater still working on it: left alone'
    $held.Dispose()
    Check ((Get-AddonStatus $cf $a @{ Two = '1' } $work).status -eq 'update' -and (Whole $ap) -eq $oldSet -and -not (Test-Path -LiteralPath $bk)) 'the check after that puts the old version back'
    New-Cut
    foreach ($f in 'TwoA', 'TwoB') { Remove-Folder (Join $ap $f); New-Toc (Join $ap $f) '## Version: 3' }
    [void](Get-AddonStatus $cf $a @{ Two = '1' } $work)
    Check ((Ver $ap 'TwoA') -eq '3' -and (Ver $ap 'TwoB') -eq '3' -and (Whole $bk) -eq $oldSet) 'a newer version installed by hand since then is never replaced, and the backup is kept'

    # A dry run looks and changes nothing, cut-off work included.
    New-Cut
    Set-Content -LiteralPath (Join $app 'Update-Addons.ps1') (Get-Content -LiteralPath (Join $src 'Update-Addons.ps1') -Raw)
    foreach ($d in '2026-06-01', '2026-06-02', '2026-06-03', '2026-06-04') { New-Toc (Join $BackupRoot $d 'Other') '## Version: x' }
    New-Toc (Join $ap '.gsu-k999999-abc123~TwoB') '## Version: old'
    $before = @(Get-FolderTree $ap; Get-FolderTree $BackupRoot; [IO.File]::ReadAllText($ConfigPath); [IO.File]::ReadAllText($StatePath)) -join '|'
    # a made-up source: the dry run stops at "could not check" right after the place where repairs happen
    Add-Content -LiteralPath (Join $app 'UpdaterCore.ps1') "`nfunction Get-Latest { throw 'no web in tests' }"
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -File (Join $app 'Update-Addons.ps1') -DryRun 6>&1 | Out-String
    $after = @(Get-FolderTree $ap; Get-FolderTree $BackupRoot; [IO.File]::ReadAllText($ConfigPath); [IO.File]::ReadAllText($StatePath)) -join '|'
    Check ($out -like '*was cut off*no web in tests*Dry run finished*' -and $before -ceq $after) 'a dry run repairs nothing, tidies no backups, and says there is cut-off work'
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -File (Join $app 'Update-Addons.ps1') 6>&1 | Out-String
    Check ($out -like "*no web in tests*1 addon(s) couldn't be checked or updated*" -and $out -notlike '*Everything is up to date*') 'the text version never says "Everything is up to date" when a check failed'

    # The AddOns folder a note is about is gone (WoW moved): the folder in use now carries on, and the old copies stay.
    New-Cut
    $wasAt = $ap; $ap = Join $box 'WoW moved' 'AddOns'; New-Toc (Join $ap 'TwoA') '## Version: old'; New-Toc (Join $ap 'TwoB') '## Version: old'
    [IO.Directory]::Move($wasAt, "$wasAt-gone"); $cf.addonsPath = $ap
    Check ((Get-AddonStatus $cf $a @{ Two = '1' } $work).status -eq 'update') 'a cut-off update in an AddOns folder that is gone: checks carry on in the new one'
    Check ((Get-Failure { Restore-LastBackup $cf }) -like "*isn't there now*nothing was changed*$bk*" -and (Whole $bk) -like 'old,old,old,- +unfinished-*' -and (Ver $ap 'TwoA') -eq 'old') 'Undo does not use that backup, and says where it is'
    $bk2 = Join $BackupRoot '2026-05-03_000000'; $a.folders = @('TwoA', 'TwoB')
    Install-Addon $cf $a $l (New-WorkFolder) $bk2 | Out-Null
    Check ((@(Restore-LastBackup $cf) -join ',') -eq 'TwoA,TwoB' -and (Ver $ap 'TwoA') -eq 'old' -and (Whole $bk) -like 'old,old,old,- +unfinished-*') 'a later update there can be undone, and the old backup is left alone'
    [IO.Directory]::Move("$wasAt-gone", $wasAt); $r = Repair-Unfinished $cf @{}
    Check ((Whole $wasAt) -eq $oldSet -and -not $r.away -and -not (Test-Path -LiteralPath $bk)) 'and when that AddOns folder is back, its old version is put back'
    ${function:Move-Folder} = $script:realMove

    # Undo after Change folder: the backup came from the other AddOns folder, so it is refused and nothing changes in either.
    Start-Fresh 'two folders'
    $a.hold = $false
    Install-Addon $cf $a $l (New-WorkFolder) $bk | Out-Null
    $first = $ap; $other = Join $box 'Other WoW été' 'AddOns'; New-Toc (Join $other 'TwoA') '## Version: mine'; New-Toc (Join $other 'TwoB') '## Version: mine'
    $was = Whole $first; $cf.addonsPath = $other
    $msg = Get-Failure { Restore-LastBackup $cf }
    Check ($msg -like "*another AddOns folder ($first)*nothing was changed*Change folder*$bk*" -and (Whole $first) -eq $was -and (Ver $other 'TwoA') -eq 'mine' -and (Ver $other 'TwoB') -eq 'mine' -and (Ver $bk 'TwoA') -eq 'old') 'Undo after Change folder refuses, names the other folder, and keeps the backup'
    $bk2 = Join $BackupRoot '2026-05-04_000000'
    Install-Addon $cf $a $l (New-WorkFolder) $bk2 | Out-Null
    Check ((@(Restore-LastBackup $cf) -join ',') -like 'TwoA,TwoB*' -and (Ver $other 'TwoA') -eq 'mine') 'an update made in the new folder, accents and all, can be undone there'
    $cf.addonsPath = "$first/"
    Check ((Restore-LastBackup $cf) -contains 'TwoA' -and (Ver $first 'TwoA') -eq 'old') 'back in the first folder (typed with a slash at the end), its own update can be undone'
    # A backup made by 1.0.11 or older doesn't say where it came from: undone as before.
    $cf.addonsPath = $first; $a.hold = $false
    Install-Addon $cf $a $l (New-WorkFolder) $bk | Out-Null
    [IO.File]::Delete((Join $bk 'addons-folder.txt'))
    Check ((Restore-LastBackup $cf) -contains 'TwoA' -and (Ver $first 'TwoA') -eq 'old') 'a backup from an older version, with no folder noted, can still be undone'

    # Cut off by a power cut: a note of only zeros doesn't block Undo, and a backup with nothing but the note is tidied away.
    $a.hold = $false
    Install-Addon $cf $a $l (New-WorkFolder) $bk | Out-Null
    [IO.File]::WriteAllText((Join $bk 'addons-folder.txt'), "$([char]0)$([char]0)")
    $bare = Join $BackupRoot '2026-05-05_000000'; New-Item -ItemType Directory $bare | Out-Null; Save-BackupFolder $bare $cf
    Remove-OldBackups
    Check (-not (Test-Path -LiteralPath $bare) -and (Test-Path -LiteralPath $bk)) 'tidying deletes a backup that holds only its folder note, and keeps the real one'
    Check ((Restore-LastBackup $cf) -contains 'TwoA' -and (Ver $first 'TwoA') -eq 'old') 'a folder note the power cut left unreadable does not block Undo'

    # Split by version 1.0.9: the file that was open is still in AddOns, the rest is in the backup. Undo must join them.
    Start-Fresh 'split'
    New-Item -ItemType Directory (Join $bk 'TwoA' 'Libs') -Force | Out-Null
    [IO.File]::Move((Join $ap 'TwoA' 'TwoA.toc'), (Join $bk 'TwoA' 'TwoA.toc'))
    [IO.File]::WriteAllText((Join $bk 'TwoA' 'Libs' 'y.lua'), 'backup'); [IO.File]::WriteAllText((Join $ap 'TwoA' 'Libs' 'y.lua'), 'other')
    $script:stuck = "AddOns${sep}TwoA$"
    $msg = Get-Failure { Restore-LastBackup $cf }
    $script:stuck = ''
    Check ($msg -like '*Nothing was changed*' -and (Test-Path -LiteralPath (Join $ap 'TwoA' 'Libs' 'x.lua'))) 'split folder, still in use: undo leaves the file where it is'
    [void](Restore-LastBackup $cf)
    Check ((Whole $ap) -eq $oldSet -and [IO.File]::ReadAllText((Join $ap 'TwoA' 'Libs' 'y.lua')) -eq 'backup' -and -not (Get-ChildItem -LiteralPath $ap -Recurse -Filter '*.gsu-part')) 'split folder: undo puts it together again, and the backup wins where both have a file'

    # Self-update in a git clone: moves to the release's tag with git, and never loses edits made in the clone.
    if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
        $pub = Join $box 'published'; $clone = Join $box 'my [clone] copy'
        New-Item -ItemType Directory $pub | Out-Null
        function Git($dir, $a) { Invoke-Git $dir "-c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false $a" }
        function Publish($v) {
            foreach ($f in 'UpdaterCore.ps1', 'VERSION') { Set-Content -LiteralPath (Join $pub $f) $v }
            $null = Git $pub 'add -A'; $null = Git $pub "commit -q -m v$v"; $null = Git $pub "tag v$v"
        }
        function Have($f) { Get-Content -LiteralPath (Join $clone $f) }
        $null = Git $pub 'init -q'; Publish '1.0.0'
        $null = Git $box "clone -q published `"$clone`""
        Set-Content -LiteralPath (Join $clone 'addons.json') 'my list'
        Publish '1.0.1'
        Set-Content -LiteralPath (Join $pub 'VERSION') 'unreleased'; $null = Git $pub 'commit -q -a -m wip'
        $msg = Get-Failure { Install-AppUpdate @{ version = '1.0.1'; tag = 'v1.0.1' } $clone }
        Check ($msg -eq '' -and (Have 'VERSION') -eq '1.0.1' -and (Have 'UpdaterCore.ps1') -eq '1.0.1') "git clone: updates itself to the release, not to unreleased work ($msg)"
        Check ((Have 'addons.json') -eq 'my list' -and -not (Git $clone 'status --porcelain -uno').Trim()) 'git clone: addon list kept, and git sees no stray changes'
        Publish '1.0.2'
        Set-Content -LiteralPath (Join $clone 'UpdaterCore.ps1') 'my edit'
        $msg = Get-Failure { Install-AppUpdate @{ version = '1.0.2'; tag = 'v1.0.2' } $clone }
        Check ($msg -like 'git said:*' -and (Have 'UpdaterCore.ps1') -eq 'my edit' -and (Have 'VERSION') -eq '1.0.1') "git clone with own edits: refused, nothing changed ($msg)"
        $msg = Get-Failure { Install-AppUpdate @{ version = '9.9.9'; tag = 'v9.9.9' } $clone }
        Check ($msg -like 'git said:*') "git clone: a release that can't be fetched says why ($msg)"
    } else { 'skip  git clone self-update (git is not installed here)' }

    # Self-update: one file that can't be replaced puts the old files back.
    $self = Join $box 'self'; New-Item -ItemType Directory (Join $self 'art') | Out-Null
    foreach ($f in 'UpdaterCore.ps1', 'VERSION') { Set-Content -LiteralPath (Join $self $f) 'mine' }
    New-Item -ItemType Directory (Join $self 'zz.txt') | Out-Null; Set-Content -LiteralPath (Join $self 'zz.txt' 'x') 'x'   # a folder where a file must go: that copy fails
    $sz = Join $box 'self.zip'; New-Zip $sz 'o-r-1/UpdaterCore.ps1', 'o-r-1/VERSION', 'o-r-1/zz.txt'
    $lock = if ($onWindows) { [IO.File]::Open((Join $self 'VERSION'), 'Open', 'Read', 'Read') }
    $msg = Get-Failure { Install-AppUpdate @{ zip = (Get-Url $sz) } $self }
    if ($lock) { $lock.Dispose() }
    Check ($msg -and (Get-Content -LiteralPath (Join $self 'UpdaterCore.ps1')) -eq 'mine' -and (Get-Content -LiteralPath (Join $self 'VERSION')) -eq 'mine') "self-update that can't finish leaves the old version whole ($msg)"


    # The window's rows after a click on a column header: each must still act on its own addon.
    foreach ($name in 'Add-AddonRow', 'Get-AddonRow', 'Set-RowStatus', 'Remove-Tracked', 'Get-InstalledText') {
        . ([scriptblock]::Create($ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }.GetNewClosure(), $true).Extent.Text))
    }
    function Update-Summary {}
    class FakeRows : Collections.ArrayList {   # stands in for the window's list
        [int] Add($on, $addon, $installed, $latest, $status) {
            $cells = @{ On = $on; Addon = $addon; Installed = $installed; Latest = $latest; Status = $status }
            foreach ($c in @($cells.Keys)) { $cells[$c] = [pscustomobject]@{ Value = $cells[$c]; ToolTipText = ''; Style = [pscustomobject]@{ ForeColor = '' } } }
            $this.Insert($this.Count, [pscustomobject]@{ Tag = $null; Cells = $cells })
            return $this.Count - 1
        }
    }
    $rows = [FakeRows]::new()
    $grid = @{ Rows = $rows }; $status = @{}; $state = @{}; $results = @{}
    $config = [pscustomobject]@{ addonsPath = $ap; addons = @('Cee', 'Ay', 'Bee' | ForEach-Object { [pscustomobject]@{ name = $_; folder = $_; hold = $false } }) }
    foreach ($x in $config.addons) { Add-AddonRow $x; $results[$x.name] = @{ status = 'current'; latest = @{ version = "v-$($x.name)" } } }
    $results['Bee'] = @{ status = 'missing'; message = 'gone' }; $state['Bee'] = '5'
    $rows.Reverse()   # as a sort would shuffle them
    foreach ($x in $config.addons) { Set-RowStatus (Get-AddonRow $x) }
    Check (-not ($rows | Where-Object { $_.Tag.name -ne $_.Cells['Addon'].Value })) 'sorted list: every row still carries its own addon'
    $bee = $rows | Where-Object { $_.Cells['Addon'].Value -eq 'Bee' }
    Check ($bee.Cells['Status'].Value -eq 'Not installed' -and $bee.Cells['Installed'].Value -eq 'not installed') 'sorted list: the missing addon reads Not installed on its own row'
    Remove-Tracked ($rows | Where-Object { $_.Cells['Addon'].Value -eq 'Cee' })
    Check (($config.addons.name -join ',') -eq 'Ay,Bee' -and ($rows.Tag.name -join ',') -eq 'Bee,Ay') 'sorted list: Stop tracking removes the addon that was clicked'
} finally {
    $env:TEMP = $oldTemp
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($known) { "$known known bug(s) - see the 'known' lines" }
if ($fail) { "$fail FAILED"; exit 1 } else { 'ALL OK' }
