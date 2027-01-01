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
    . ([scriptblock]::Create($ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-AddonsPath' }, $true).Extent.Text))
    function Show-Folder { }
    $config = $cf; $state = @{ Mine = 'v2' }; Save-State $state
    Set-AddonsPath $ap
    Check ($state.Count -eq 0 -and (Read-State).Count -eq 0) 'the window forgets the old folder''s versions too'
} finally {
    $env:TEMP = $oldTemp
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { "$fail FAILED"; exit 1 }
'ALL OK'
