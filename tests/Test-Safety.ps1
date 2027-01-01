# Self-check (offline): rare ways a player's addons, backups or list could get lost or the updater could be fooled.
# Works in a throwaway folder - never touches the real AddOns, addons.json or TEMP. Runs on Windows PowerShell 5.1 and PowerShell 7.
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-Safety.ps1
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot -Parent
$oldTemp = $env:TEMP
$box = Join-Path $(if ($env:TEMP) { $env:TEMP } else { [IO.Path]::GetTempPath() }) ('gsu-safe-' + [guid]::NewGuid().ToString('N'))
function Join { $p = $args[0]; foreach ($x in @($args | Select-Object -Skip 1)) { $p = Join-Path $p $x }; $p }   # Join-Path takes only two parts in 5.1
$app = Join $box 'app'; $ap = Join $box 'WoW' 'AddOns'
New-Item -ItemType Directory $app, $ap, (Join $box 'temp') | Out-Null
foreach ($f in 'UpdaterCore.ps1', 'Update-Addons.ps1') { Copy-Item -LiteralPath (Join $src $f) -Destination $app }
$env:TEMP = Join $box 'temp'
$fail = 0
function Check($ok, $what) { if ($ok) { "ok    $what" } else { "FAIL  $what"; $script:fail++ } }
function Get-Failure([scriptblock]$b) { try { & $b | Out-Null; '' } catch { $_.Exception.Message } }
function New-Zip($path, [string[]]$entries) {
    $z = [IO.Compression.ZipFile]::Open($path, 'Create')
    foreach ($e in $entries) { $w = New-Object IO.StreamWriter($z.CreateEntry($e).Open()); $w.Write('## Version: new'); $w.Dispose() }
    $z.Dispose()
}
function New-Toc($dir, $text) { New-Item -ItemType Directory $dir -Force | Out-Null; [IO.File]::WriteAllText((Join $dir ((Split-Path $dir -Leaf) + '.toc')), $text) }
function New-Latest($name, [string[]]$entries) { $p = Join $box "$name.zip"; New-Zip $p $entries; @{ version = $name; url = (New-Object Uri $p).AbsoluteUri; file = "$name.zip" } }
function Ver($name) { "$(Get-TocVersion (Join $ap $name))" -replace '^## Version: ' }
function Start-Text([string[]]$more) { Start-Process $exe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join $app 'Update-Addons.ps1')`"") + $more) -NoNewWindow -PassThru -RedirectStandardOutput (Join $box 'out.txt') }

try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $exe = (Get-Process -Id $PID).Path

    # The Startup folder can be missing: Windows then answers with an empty path, which used to stop the whole app at load with no message.
    $noStartup = Join $app 'NoStartup.ps1'
    [IO.File]::WriteAllText($noStartup, [IO.File]::ReadAllText((Join $app 'UpdaterCore.ps1')).Replace("[Environment]::GetFolderPath('Startup')", "''"))
    $msg = Get-Failure { . $noStartup }
    Check ($msg -eq '') "no Startup folder on this PC: the updater still starts ($msg)"
    if ($msg) { [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), [IO.File]::ReadAllText((Join $app 'UpdaterCore.ps1')).Replace("[Environment]::GetFolderPath('Startup')", "'$box'")) }   # so the rest can run
    . (Join $app 'UpdaterCore.ps1')

    # A release zipped wrongly (the addon one folder too deep, or loose in the zip) has nothing WoW can load. Installing it took the working addon away.
    $a = [pscustomobject]@{ name = 'Mine'; source = 'github'; folder = 'Mine'; folders = @('Mine'); hold = $false }
    $cf = [pscustomobject]@{ addonsPath = $ap; flavor = 'forever'; addons = @($a) }
    New-Toc (Join $ap 'Mine') '## Version: old'
    foreach ($case in @(@{ n = 'deep'; e = 'Mine-2.0/Mine/Mine.toc', 'Mine-2.0/Mine/x.lua' }, @{ n = 'loose'; e = 'Mine.toc', 'Libs/x.lua' })) {
        $l = New-Latest $case.n $case.e
        $msg = Get-Failure { Install-Addon $cf $a $l (New-WorkFolder) (Join $BackupRoot '2026-01-01_000000') }
        Check ($msg -like 'download had no addon folders*' -and (Ver 'Mine') -eq 'old' -and @(Get-ChildItem -LiteralPath $ap).Count -eq 1) "a wrongly packed release ($($case.n)) is refused and the working addon stays ($msg)"
        Get-ChildItem -LiteralPath $ap -Force | Remove-Item -Recurse -Force; New-Toc (Join $ap 'Mine') '## Version: old'; $a.folders = @('Mine')
    }
    $l = New-Latest 'data' 'Mine/Mine_Forever.toc', 'MineData/pic.tga'
    Check ((@(Install-Addon $cf $a $l (New-WorkFolder) (Join $BackupRoot '2026-01-01_000000')) -join ',') -eq 'Mine,MineData') 'a folder without a .toc next to a real addon folder still goes in'

    # Windows cleans old files out of TEMP, and unpacked files carry the author's old dates. Update must not install what is left.
    $l = New-Latest 'whole' 'Mine/Mine.toc', 'Mine/Libs/lib.lua'; $work = New-WorkFolder
    $d = Expand-Release $l $work
    [IO.File]::Delete((Join $d.FullName 'Libs' 'lib.lua'))
    $d = Expand-Release $l $work
    Check (Test-Path -LiteralPath (Join $d.FullName 'Libs' 'lib.lua')) 'a file cleaned out of the unpacked copy: it is unpacked again, not installed with a hole in it'
    [IO.File]::Delete("$(Split-Path $d.FullName -Parent).zip")
    $msg = Get-Failure { $script:d2 = @(Expand-Release $l $work) }
    Check ($msg -eq '' -and $d2.Count -eq 1 -and (Test-Path -LiteralPath (Join $d2[0].FullName 'Libs' 'lib.lua'))) "the zip cleaned out but its unpacked folder still there: downloaded again ($msg)"

    # A clock set back (flat battery, end of daylight time): a new backup still has to be the newest, or tidying deletes it and Undo picks another.
    Get-ChildItem -LiteralPath $BackupRoot -Force | Remove-Item -Recurse -Force
    foreach ($y in '2090-01-01_000000', '2090-01-02_000000', '2090-12-31_235959') { New-Toc (Join $BackupRoot $y 'Mine') '## Version: older' }
    Get-ChildItem -LiteralPath $ap -Force | Remove-Item -Recurse -Force; New-Toc (Join $ap 'Mine') '## Version: old'
    $bk = New-BackupPath
    Install-Addon $cf $a $l $work $bk | Out-Null
    Remove-OldBackups
    Check ((Test-Path -LiteralPath (Join $bk 'Mine')) -and @(Get-Backups)[0].Name -eq (Split-Path $bk -Leaf)) "clock set back: the new backup is kept and is the newest ($(Split-Path $bk -Leaf))"
    Restore-LastBackup $cf | Out-Null
    Check ((Ver 'Mine') -eq 'old') "clock set back: Undo puts back the version from the last update ($(Ver 'Mine'))"
    Get-ChildItem -LiteralPath $BackupRoot -Force | Remove-Item -Recurse -Force
    $was = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = New-Object Globalization.CultureInfo 'th-TH'
        $name = Split-Path (New-BackupPath) -Leaf
    } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $was }
    Check ($name -match "^$([datetime]::Now.Year)-") "Windows set to Thai (year 2570): backups keep one calendar, so they still sort by age ($name)"

    # The window's worker thread, from a folder with a curly apostrophe in its name (PowerShell reads that as a quote too).
    foreach ($q in [char]0x2019, "'") {
        $odd = Join $box "Sam${q}s PC"; New-Item -ItemType Directory $odd | Out-Null
        Copy-Item -LiteralPath (Join $app 'UpdaterCore.ps1') -Destination $odd
        $msg = Get-Failure { & {
            . (Join $odd 'UpdaterCore.ps1')
            function Test-UiThread { $true }
            if (-not ('System.Windows.Forms.Application' -as [type])) {
                try { Add-Type -AssemblyName System.Windows.Forms } catch { Add-Type 'namespace System.Windows.Forms { public class Application { public static void DoEvents() {} } }' }
            }
            $script:Worker = $null
            $r = Invoke-Background { $Root }
            $list = New-Object Collections.ArrayList; Invoke-Background { param($c, $t) [void]$t.Add($c) } @('line', $list)   # how Undo hands back what to tell
            if ($list.Count -ne 1) { throw 'the list did not come back' }
            $script:Worker.Dispose(); $script:Worker = $null
            if ((Split-Path $r -Leaf) -ne (Split-Path $odd -Leaf)) { throw "worker answered '$r'" }
        } }
        Check ($msg -eq '') "updater in a folder called $(Split-Path $odd -Leaf): the window's worker starts ($msg)"
    }

    # The check at sign-in waits a minute first. A list changed in the window meanwhile must not be put back by it.
    . (Join $app 'UpdaterCore.ps1')
    Get-ChildItem -LiteralPath $ap -Force | Remove-Item -Recurse -Force
    New-Toc (Join $ap 'Mine') '## Version: old'
    $a.hold = $false; $cf.addons = @($a); Save-Config $cf
    $bk = Join $BackupRoot '2026-02-01_000000'; New-Toc (Join $bk 'Else') '## Version: x'
    (New-Note $bk 'undo' $cf $null @(@{ name = 'Mine'; saved = 'Mine'; had = $true; new = $true; old = '## Version: old'; now = '## Version: new' })).Dispose()   # an undo cut off just before its last save
    Add-Content -LiteralPath (Join $app 'UpdaterCore.ps1') "`nfunction Get-Latest { @{ version = 'v2'; url = 'x'; file = 'x.zip' } }"
    Save-State @{ Mine = 'v2'; Added = 'v2' }
    $go = Join $box 'go'
    $core = [IO.File]::ReadAllText((Join $app 'UpdaterCore.ps1'))
    [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), $core + "`nfunction Start-Sleep(`$Seconds, `$Milliseconds) { if (`$Seconds) { [IO.File]::WriteAllText('$go.1', ''); while (-not [IO.File]::Exists('$go.2')) { [Threading.Thread]::Sleep(20) } } else { [Threading.Thread]::Sleep(`$Milliseconds) } }`nfunction Show-UpdateNotice {}")
    $p = Start-Text '-Notify', '-NoticeSeconds', '0'
    for ($i = 0; $i -lt 1500 -and -not [IO.File]::Exists("$go.1"); $i++) { Start-Sleep -Milliseconds 20 }
    $cf.addons = @($a) + [pscustomobject]@{ name = 'Added'; source = 'github'; folder = 'Mine'; hold = $false }
    Save-Config $cf; [IO.File]::WriteAllText("$go.2", '')
    [void]$p.WaitForExit(60000)
    $c = Read-Config
    Check ((@($c.addons.name) -join ',') -eq 'Mine,Added' -and $c.addons[0].hold -and -not (Get-Notes $bk)) "sign-in check: an addon added while it waited stays on the list ($($c.addons.name -join ','))"

    # The saved AddOns folder is gone and another one is found: what was installed in the old one says nothing about this one.
    Get-ChildItem -LiteralPath $BackupRoot -Force | Remove-Item -Recurse -Force
    $l = New-Latest 'v2' 'Mine/Mine.toc'
    $a.hold = $false; $cf.addons = @($a); $cf.addonsPath = Join $box 'unplugged' 'AddOns'; Save-Config $cf; Save-State @{ Mine = 'v2' }
    [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), $core + "`nfunction Find-AddonsPath { '$ap' }`nfunction Get-Latest { @{ version = 'v2'; url = '$($l.url)'; file = 'v2.zip' } }")
    (Start-Text @()).WaitForExit(60000) | Out-Null
    Check ((Ver 'Mine') -eq 'new') "another AddOns folder found at start: its old version is updated, not called up to date ($(Ver 'Mine'))"
    # ...also when that first run couldn't check anything: the next run must not go by the old folder's versions.
    Get-ChildItem -LiteralPath $ap, $BackupRoot -Force | Remove-Item -Recurse -Force; New-Toc (Join $ap 'Mine') '## Version: old'
    $found = [IO.File]::ReadAllText((Join $app 'UpdaterCore.ps1'))
    Save-Config $cf; Save-State @{ Mine = 'v2' }
    [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), $found + "`nfunction Get-Latest { throw 'offline' }")
    (Start-Text @()).WaitForExit(60000) | Out-Null
    $moved = (Read-Config).addonsPath -eq $ap
    [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), $found)
    (Start-Text @()).WaitForExit(60000) | Out-Null
    Check ($moved -and (Ver 'Mine') -eq 'new') "another AddOns folder found while offline: the next run updates it ($(Ver 'Mine'))"
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join $src 'Addon-Updater.ps1'), [ref]$null, [ref]$null)
    foreach ($name in 'Set-AddonsPath', 'Confirm-Folder', 'Restart-Window') {
        . ([scriptblock]::Create($ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }.GetNewClosure(), $true).Extent.Text))
    }
    function Show-Folder { }
    $config = $cf; $state = @{ Mine = 'v2' }; Save-State $state
    [void](Set-AddonsPath $ap)
    Check ($state.Count -eq 0 -and (Read-State).Count -eq 0) 'the window forgets the old folder''s versions too'

    # ---------- Change folder: another WoW version's folder ----------
    foreach ($case in @(
            @('C:\World of Warcraft\_retail_\Interface\AddOns', '_retail_'), @('D:/WoW/_classic_era_/Interface/AddOns/', '_classic_era_'), @('C:\WoW\_RETAIL_\interface\addons', '_RETAIL_'),
            @('C:\World of Warcraft\_forever_\Interface\AddOns', ''), @('C:\WoW\_Forever_\Interface\AddOns\', ''), @('D:\_games_\WoW\_forever_\Interface\AddOns', ''),
            @('D:\_games_\My WoW\Interface\AddOns', ''), @('D:\Games\WoW\Interface\AddOns', ''), @('E:\_backup_\AddOns', ''), @('', ''))) {
        Check ("$(Get-OtherGame $case[0])" -ceq $case[1]) "'$($case[0])' belongs to another WoW version: '$($case[1])'"
    }
    # The real question needs the window, so a stand-in answers. Its words and the default button come from the real call.
    $real = ${function:Confirm-Folder}.ToString()
    . ([scriptblock]::Create('function Confirm-Folder($path) {' + $real.Substring($real.IndexOf('$game =')).Replace('[Windows.Forms.MessageBox]::Show(', 'Ask (') + '}'))
    function Ask($a) { $script:asked = $a; $script:answer }
    $retail = Join $box '_retail_' 'Interface' 'AddOns'; $config.addonsPath = $ap; Save-Config $config; $state = @{ Mine = 'v2' }; Save-State $state
    $script:answer = 'No'; $script:asked = $null; $ok = Set-AddonsPath $retail
    Check (-not $ok -and $asked[0] -like '*another version of WoW (_retail_)*Use it anyway?' -and $asked[4] -eq 'Button2' -and $config.addonsPath -eq $ap -and (Read-Config).addonsPath -eq $ap -and (Read-State).Mine -eq 'v2') 'picking _retail_ and saying No (the default) changes nothing'
    $script:answer = 'Yes'; $ok = Set-AddonsPath $retail
    Check ($ok -and (Read-Config).addonsPath -eq $retail) 'saying Yes uses it'
    $script:asked = $null; $ok = Set-AddonsPath $ap
    Check ($ok -and -not $asked -and (Read-Config).addonsPath -eq $ap) 'a folder with another layout is taken without a question'

    # ---------- Undo: folders the update added ----------
    function Start-Undo($others) {
        Get-ChildItem -LiteralPath $ap, $BackupRoot -Force | Remove-Item -Recurse -Force
        $script:a = [pscustomobject]@{ name = 'Mine'; source = 'github'; folder = 'Mine'; folders = @('Mine'); hold = $false }
        $script:cf = [pscustomobject]@{ addonsPath = $ap; flavor = 'forever'; addons = @($a) + @($others) }
        New-Toc (Join $ap 'Mine') '## Version: old'
        $script:bk = New-BackupPath
        Install-Addon $cf $a (New-Latest "u$([guid]::NewGuid().ToString('N'))" 'Mine/Mine.toc', 'MineNew/MineNew.toc', 'MineLib/MineLib.toc') (New-WorkFolder) $bk | Out-Null
        $script:tell = New-Object Collections.ArrayList
    }
    $line = '{0} was added by that update and is still there. Remove it if the addon misbehaves.'
    Start-Undo; $names = @(Restore-LastBackup $cf $tell)
    Check (($names -join ',') -eq 'Mine' -and (@($tell | Sort-Object) -join '|') -eq "$($line -f 'MineLib')|$($line -f 'MineNew')") "Undo tells about both added folders ($($tell -join '|'))"
    Check ((Ver 'Mine') -eq 'old' -and (Ver 'MineNew') -eq 'new' -and (Ver 'MineLib') -eq 'new') 'and deletes neither'
    Start-Undo ([pscustomobject]@{ name = 'Other'; folder = 'MineLib' }); Remove-Folder (Join $ap 'MineNew')
    [void](Restore-LastBackup $cf $tell)
    Check ($tell.Count -eq 0) "not about one that is gone, or one that another addon on the list uses ($($tell -join '|'))"
    Start-Undo   # a second addon in the same update, installed for the first time: nothing of it is undone, so nothing to tell
    $b = [pscustomobject]@{ name = 'Fresh'; folder = 'Fresh' }; $cf.addons += $b
    Install-Addon $cf $b (New-Latest 'fresh' 'Fresh/Fresh.toc') (New-WorkFolder) $bk | Out-Null
    [IO.File]::AppendAllText((Join $bk 'added-folders.txt'), "{ cut off`r`n")
    [void](Restore-LastBackup $cf $tell)
    Check ($tell.Count -eq 2 -and ($tell -join '') -notlike '*Fresh*') 'an addon that update installed for the first time is not mentioned, and a damaged line is skipped'
    Start-Undo; [IO.File]::Delete((Join $bk 'added-folders.txt')); [void](Restore-LastBackup $cf $tell)
    Check ((Ver 'Mine') -eq 'old' -and $tell.Count -eq 0) 'a backup from an older version, with no such note, is undone as before'
    $bare = Join $BackupRoot '2026-01-01_000000'; New-Item -ItemType Directory $bare | Out-Null
    foreach ($n in 'addons-folder.txt', 'added-folders.txt') { [IO.File]::WriteAllText((Join $bare $n), 'x') }
    Remove-OldBackups
    Check (-not (Test-Path -LiteralPath $bare)) 'tidying deletes a backup with only notes in it'

    # An update that takes a folder out, then Undo: that folder is the addon's again, so updating again takes it out again.
    foreach ($beside in $false, $true) {
        Start-Undo; Get-ChildItem -LiteralPath $ap, $BackupRoot -Force | Remove-Item -Recurse -Force
        foreach ($f in 'Mine', 'MineOld') { New-Toc (Join $ap $f) '## Version: old' }
        $a.folders = @('Mine', 'MineOld'); Save-Config $cf; $script:RereadList = $beside
        $l = New-Latest "drop$beside" 'Mine/Mine.toc'
        Install-Addon $cf $a $l (New-WorkFolder) (New-BackupPath) | Out-Null
        $gone = -not (Test-Path -LiteralPath (Join $ap 'MineOld'))
        [void](Restore-LastBackup $cf $tell)
        $c = Read-Config; $b = $c.addons[0]
        Check ($gone -and (Ver 'MineOld') -eq 'old' -and (@($b.folders) -join ',') -eq 'Mine,MineOld' -and $b.hold -and -not $tell.Count) "Undo gives the addon its dropped folder back ($(@($b.folders) -join ','))"
        Install-Addon $c $b $l (New-WorkFolder) (New-BackupPath) | Out-Null
        Check ((Ver 'Mine') -eq 'new' -and -not (Test-Path -LiteralPath (Join $ap 'MineOld'))) 'and updating again takes it out again, not leaving the old one beside the new version'
        $script:RereadList = $false
    }

    # A folder the update only overwrote (the player's own, or another addon's) is not the addon's after Undo, so a later update never takes it out.
    function Start-Lib($others) {
        Start-Undo $others; Get-ChildItem -LiteralPath $ap, $BackupRoot -Force | Remove-Item -Recurse -Force
        New-Toc (Join $ap 'Mine') '## Version: old'; New-Toc (Join $ap 'Lib') '## Version: theirs'; $a.folders = @('Mine'); $a.hold = $false; Save-Config $cf
    }
    function Up([string[]]$f) { Install-Addon $cf $a (New-Latest "lib$([guid]::NewGuid().ToString('N'))" @($f | ForEach-Object { "$_/$_.toc" })) (New-WorkFolder) (New-BackupPath) | Out-Null }
    $other = [pscustomobject]@{ name = 'LibAddon'; folder = 'Lib'; folders = @('Lib'); hold = $false }
    foreach ($beside in $false, $true) {
        foreach ($case in @(
                @{ what = "the player's own folder"; do = { Up 'Mine', 'Lib'; [void](Restore-LastBackup $cf $tell) } },
                @{ what = "the player's own folder, two updates undone"; do = { Up 'Mine', 'Lib'; Up 'Mine'; [void](Restore-LastBackup $cf $tell); [void](Restore-LastBackup $cf $tell) } },
                @{ what = 'killed before the list was saved, with a folder added too'; do = { Up 'Mine', 'Lib', 'New'; $a.folders = @('Mine'); Save-Config $cf; [void](Restore-LastBackup $cf $tell) }; last = 'Mine', 'New' },
                @{ what = "another addon's folder, that addon no longer tracked"; others = $other; do = { Up 'Mine', 'Lib', 'New'; Up 'Mine', 'New'; [void](Restore-LastBackup $cf $tell); [void](Restore-LastBackup $cf $tell); $cf.addons = @($a); Save-Config $cf }; last = 'Mine', 'New' })) {
            Start-Lib $case.others; $script:RereadList = $beside
            . $case.do
            $back = Ver 'Lib'; $list = @((Read-Config).addons)[0]; $was = @($list.folders) -join ','
            Up $(if ($case.last) { $case.last } else { 'Mine' })
            $script:RereadList = $false
            Check ($back -eq 'theirs' -and (Ver 'Lib') -eq 'theirs' -and $list.hold -and @($list.folders) -notcontains 'Lib' -and (Ver 'Mine') -eq 'new') "overwritten, undone, updated again ($($case.what); beside a window: $beside): left alone ($was)"
        }
    }
    # A line that doesn't say whose the folders were changes nothing in the list.
    Start-Lib; Up 'Mine', 'Lib'
    [IO.File]::WriteAllText((Join @(Get-Backups)[0].FullName 'added-folders.txt'), "{`"addon`":`"Mine`",`"had`":[`"Mine`",`"Lib`"],`"added`":[]}`r`n`r`n")
    [void](Restore-LastBackup $cf $tell)
    Check ((@($a.folders | Sort-Object) -join ',') -eq 'Lib,Mine' -and $a.hold -and (Ver 'Lib') -eq 'theirs') 'a note without whose folders they were: Undo works and leaves the list as it is'

    # ---------- a drive that isn't there ----------
    # Join-Path is an error then. The window used to stop before it opened, with no message.
    [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), $core)   # the real Find-AddonsPath again
    $q = @('Q', 'X', 'Y', 'W' | Where-Object { -not (Get-PSDrive $_ -ErrorAction SilentlyContinue) })[0]
    & {
        . (Join $app 'UpdaterCore.ps1')
        . ([scriptblock]::Create($ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-InstalledText' }, $true).Extent.Text))
        foreach ($at in "${q}:\World of Warcraft\_retail_\", "${q}:\_retail_") {
            function Get-ItemProperty { [pscustomobject]@{ InstallPath = $at } }
            $msg = Get-Failure { Find-AddonsPath ('_nothing_' + [guid]::NewGuid().ToString('N')) }
            Check ($msg -eq '') "WoW's registry entry points at $at, a drive that isn't there: no error ($msg)"
        }
        function Get-ItemProperty { [pscustomobject]@{ InstallPath = (Join $box 'Reg WoW [1]') + '\_retail_\' } }
        New-Item -ItemType Directory (Join $box 'Reg WoW [1]' '_reg_' 'Interface' 'AddOns') | Out-Null
        $got = Find-AddonsPath '_reg_'
        Check ($got -and (Test-Path -LiteralPath $got)) "the folder beside the registry's one is still found ($got)"
        $config = [pscustomobject]@{ addonsPath = "${q}:\WoW\_forever_\Interface\AddOns" }; $state = @{}
        $msg = Get-Failure { Get-InstalledText ([pscustomobject]@{ name = 'Mine'; folder = 'Mine' }) }
        Check ($msg -eq '') "the saved AddOns folder is on a drive that isn't there: the list still shows ($msg)"
    }

    # ---------- adding addons ----------
    & {
        . (Join $app 'UpdaterCore.ps1')
        $c = [pscustomobject]@{ addonsPath = (Join $box 'ids' 'AddOns'); flavor = 'forever'; curseforgeGameVersionTypeId = 88568; addons = @() }
        # "Forever" in the addon's own name is not the "-forever" ending some releases use.
        foreach ($case in @(@('ForeverFishing-v1.zip', $false), @('Pawn-2.14.7-Forever.zip', $true))) {
            function Get-Json($url) { [pscustomobject]@{ tag_name = 'v1'; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = $case[0]; browser_download_url = 'u' }) } }
            $e = New-GithubEntry $c 'https://github.com/owner/repo'
            $msg = Get-Failure { Get-GithubLatest $c $e }
            Check ($msg -eq '' -and [bool]$e.assetPattern -eq $case[1]) "added by link, its zip is $($case[0]): the next check finds that zip ($msg)"
        }
        # A Project ID that isn't a number, next to a good one.
        function Get-Json($url) { throw [Net.WebException]'offline' }
        New-Toc (Join $c.addonsPath 'Bad') '## X-Curse-Project-ID: XXXXX'; New-Toc (Join $c.addonsPath 'Big') '## X-Curse-Project-ID: 99999999999'; New-Toc (Join $c.addonsPath 'Good') '## X-Curse-Project-ID: 77'
        $msg = Get-Failure { $script:f = @(Find-NewAddons $c) }
        Check ($msg -eq '' -and ($script:f.name -join ',') -eq 'Good,WoWInterface addons') "Find my addons: one addon with a made-up Project ID doesn't stop the search ($msg)"
    }

    # ---------- the text version beside an open window ----------
    Start-Undo; $a.hold = $false; $a.folders = @('Mine'); Save-Config $cf
    $script:RereadList = $true
    $mem = Read-Config   # what the text version read when it started
    $cf.addons = @($cf.addons[0], [pscustomobject]@{ name = 'Added'; folder = 'Added'; hold = $false }); $cf.addons[0].hold = $true; Save-Config $cf   # the window adds one and unticks another
    Install-Addon $mem $mem.addons[0] (New-Latest 'beside' 'Mine/Mine.toc', 'MineNew/MineNew.toc') (New-WorkFolder) (New-BackupPath) | Out-Null
    $now = Read-Config
    Check (($now.addons.name -join ',') -eq 'Mine,Added' -and $now.addons[0].hold -eq $true -and ($now.addons[0].folders -join ',') -eq 'Mine,MineNew') "an update in the text version keeps what the window saved meanwhile ($($now.addons.name -join ','))"
    $now.addons[0].hold = $false; Save-Config $now
    [void](Restore-LastBackup $mem)
    $now = Read-Config
    Check (($now.addons.name -join ',') -eq 'Mine,Added' -and $now.addons[0].hold -eq $true -and -not $now.addons[1].hold) 'so does Undo there, and it still switches the addon off'
    $script:RereadList = $false

    # ---------- one window at a time ----------
    # Other PowerShells stand in for other windows: each says what it got, then holds it until told to stop (or is killed).
    [IO.File]::WriteAllText((Join $app 'UpdaterCore.ps1'), $core)
    [IO.File]::WriteAllText((Join $app 'win.ps1'), @'
param($core, $out, [int]$wait)
. $core
$l = Enter-OneWindow $wait
[IO.File]::WriteAllText("$out.tmp", $(if ($l) { 'mine' } else { 'taken' })); [IO.File]::Move("$out.tmp", $out)
if ($l) { for ($i = 0; $i -lt 600 -and -not [IO.File]::Exists("$out.stop"); $i++) { Start-Sleep -Milliseconds 100 } }
Exit-OneWindow $l
'@)
    function Open-Win($n, $wait = 0, $from = $app) { Start-Process $exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join $app 'win.ps1')`"", "`"$(Join $from 'UpdaterCore.ps1')`"", "`"$(Join $box $n)`"", $wait) -NoNewWindow -PassThru }
    function Read-Win($n) { $f = Join $box $n; for ($i = 0; $i -lt 400 -and -not [IO.File]::Exists($f); $i++) { Start-Sleep -Milliseconds 50 }; if ([IO.File]::Exists($f)) { [IO.File]::ReadAllText($f) } else { 'no answer' } }
    $w1 = Open-Win 'w1'; $r1 = Read-Win 'w1'
    Check ($r1 -eq 'mine' -and -not (Enter-OneWindow)) 'a second window is refused while the first is open'
    $w2 = Open-Win 'w2' 0 $odd; $r2 = Read-Win 'w2'; [IO.File]::WriteAllText((Join $box 'w2.stop'), '')
    Check ($r2 -eq 'mine') 'an updater in another folder has its own'
    $p = Start-Text '-Notify', '-NotifyDelay', '0', '-NoticeSeconds', '0'
    Check ($p.WaitForExit(60000)) 'the sign-in check runs beside an open window'
    $keep = New-Object Threading.Mutex $false, "Local\GrumpySharkUpdater-$((Get-FullPath $Root).ToLowerInvariant() -replace '[\\/:]', '_')"   # keeps the lock in being, so the next one sees it was abandoned
    $w1.Kill(); $w1.WaitForExit()
    $l = Enter-OneWindow 5000
    Check ([bool]$l) 'a window that crashed does not keep the next one out'
    $keep.Dispose()
    # the self-update: this window lets go, then starts the new one
    $script:oneWindow = $l; $script:started = $null; if (-not $env:WINDIR) { $env:WINDIR = $box }
    $w3 = Open-Win 'w3' 10000   # waiting already, like a new window that is quicker than the old one
    Start-Sleep -Milliseconds 1500
    $early = [IO.File]::Exists((Join $box 'w3'))
    function Start-Process { $script:started = "$args"; $script:heldThen = [bool]$script:oneWindow }
    Restart-Window
    Remove-Item function:Start-Process
    Check (-not $early -and (Read-Win 'w3') -eq 'mine') 'self-update: the new window waits for the old one, then opens'
    Check (-not $script:heldThen -and $script:started -like '*-Reopen') "and it is started with -Reopen after the lock is let go ($script:started)"
    $t = Measure-Command { $l = Enter-OneWindow 1000 }
    Check (-not $l -and $t.TotalMilliseconds -ge 900 -and $t.TotalMilliseconds -lt 8000) 'and it gives up when the old one never closes'
    [IO.File]::WriteAllText((Join $box 'w3.stop'), ''); [void]$w3.WaitForExit(20000)
    $l = Enter-OneWindow 5000; Check ([bool]$l) 'closed: the next window opens'; Exit-OneWindow $l; Exit-OneWindow $null
    # A self-update cut off halfway: this window script with the UpdaterCore.ps1 from before, which has no lock and no Get-OtherGame.
    # It must still open and take the update again. Its start, end and restart run here in a PowerShell with no core at all.
    $start = $ast.Find({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Extent.Text -like '*= Enter-OneWindow*' }, $true).Extent.Text
    $end = $ast.Find({ param($n) $n -is [Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -like '*$form.ShowDialog()*' }, $true).Extent.Text
    $funcs = @('Confirm-Folder', 'Restart-Window' | ForEach-Object { $name = $_; $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }.GetNewClosure(), $true).Extent.Text }) -join "`n"
    foreach ($part in @(
            @{ what = 'opens'; code = "`$oneWindow = `$null; `$Screenshot = ''; `$Reopen = `$true`n$start`n'ok'" },
            @{ what = 'closes'; code = "`$oneWindow = `$null; `$form = [pscustomobject]@{} | Add-Member -PassThru ScriptMethod ShowDialog { }`n$end`n'ok'" },
            @{ what = 'takes the AddOns folder it finds'; code = "$funcs`nif (Confirm-Folder 'C:\WoW\_forever_\Interface\AddOns') { 'ok' }" },
            @{ what = 'reopens after the next update'; code = "$funcs`nfunction Start-Process { 'ok' }`nRestart-Window" })) {
        $ps = [PowerShell]::Create(); $out = @()
        $msg = Get-Failure { $script:out = @($ps.AddScript("`$ErrorActionPreference = 'Stop'`n$($part.code)").Invoke()) }; $ps.Dispose()
        Check ($msg -eq '' -and "$script:out" -eq 'ok') "self-update cut off with the old core still there: the window $($part.what) ($msg)"
    }
    $text = [IO.File]::ReadAllText((Join $src 'Update-Addons.ps1'))
    Check ($text -notlike '*OneWindow*') 'the text version and the sign-in check never take the lock'
} finally {
    $env:TEMP = $oldTemp
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { "$fail FAILED"; exit 1 }
'ALL OK'
