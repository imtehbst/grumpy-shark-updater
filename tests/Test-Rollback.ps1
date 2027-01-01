# Self-check (offline, Windows only): with a real file held open anywhere, an update or Undo of a multi-folder addon
# leaves every folder old or every folder new, with a usable backup, and works once the file is closed.
# Undo also switches the restored addon's updates off. Works in a throwaway folder - never touches the real AddOns.
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-Rollback.ps1
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot -Parent
$box = Join-Path $env:TEMP ('gsu-rb-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory "$box\app\backups", "$box\AddOns" | Out-Null
Copy-Item "$src\UpdaterCore.ps1" "$box\app"
function Assert($ok, $msg) { if (-not $ok) { throw "FAIL: $msg" }; "ok   $msg" }

try {
    . "$box\app\UpdaterCore.ps1"
    $addon = [pscustomobject]@{ name = 'Multi'; source = 'github'; folder = 'MultiA'; hold = $false }
    $cfg = [pscustomobject]@{ addonsPath = "$box\AddOns"; flavor = 'forever'; addons = @($addon) }
    Save-Config $cfg
    foreach ($f in 'MultiA', 'MultiB') {
        New-Item -ItemType Directory "$box\AddOns\$f" | Out-Null
        '## Version: old' | Set-Content "$box\AddOns\$f\$f.toc"
    }
    # A release zip holding new copies of both folders, "downloaded" from a file:// link.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = Join-Path $box 'Multi-2.zip'
    $z = [IO.Compression.ZipFile]::Open($zip, 'Create')
    foreach ($f in 'MultiA', 'MultiB') {
        $w = New-Object IO.StreamWriter($z.CreateEntry("$f/$f.toc").Open()); $w.Write('## Version: new'); $w.Dispose()
    }
    $z.Dispose()
    $latest = @{ version = '2'; url = ([uri]$zip).AbsoluteUri; file = 'Multi-2.zip' }

    # 1. MultiA goes in, MultiB can't (a file in it is held open): both must end up old again.
    $work = New-WorkFolder
    $ready = Expand-Release $latest $work
    $lock = [IO.File]::Open((Join-Path ($ready | Where-Object Name -eq 'MultiB').FullName 'MultiB.toc'), 'Open', 'Read', 'None')
    try { Install-Addon $cfg $addon $latest $work (Join-Path $box 'app\backups\1') | Out-Null; $threw = $false } catch { $threw = $true } finally { $lock.Dispose() }
    Assert $threw 'install reports the failure'
    Assert ((Get-Content "$box\AddOns\MultiA\MultiA.toc") -match 'old') 'MultiA put back to the old version too'
    Assert ((Get-Content "$box\AddOns\MultiB\MultiB.toc") -match 'old') 'MultiB kept the old version'

    # 2. A working install, then Undo: old versions back and the addon's updates switched off.
    Remove-Item $work -Recurse -Force; $work = New-WorkFolder
    Install-Addon $cfg $addon $latest $work (Join-Path $box 'app\backups\2') | Out-Null
    Assert ((Get-Content "$box\AddOns\MultiB\MultiB.toc") -match 'new') 'normal install works'
    Get-ChildItem "$box\app\backups" -Directory | Where-Object { -not (Get-ChildItem $_.FullName) } | Remove-Item
    $names = Restore-LastBackup $cfg
    Assert (($names -contains 'MultiA') -and ((Get-Content "$box\AddOns\MultiA\MultiA.toc") -match 'old')) 'undo puts the old version back'
    Assert ((Read-Config).addons[0].hold -eq $true) "undo switches the addon's updates off"
    Remove-Item $work -Recurse -Force

    # 3. A real open file at every spot that matters: first or last file, folder 1 or 2, during the update or Undo,
    #    moving on one drive and (AlwaysCopy) the way it goes between two drives.
    $script:MoveTries = 2   # don't wait 3 s for each file we hold on purpose
    $files = 'aaa first.lua', 'Libs\deep.lua', 'zzz last.lua'
    $zip = Join-Path $box 'Multi-3.zip'
    $z = [IO.Compression.ZipFile]::Open($zip, 'Create')
    foreach ($f in 'MultiA', 'MultiB') {
        foreach ($n in @("$f.toc") + $files) { $w = New-Object IO.StreamWriter($z.CreateEntry("$f/$($n -replace '\\', '/')").Open()); $w.Write("## Version: new"); $w.Dispose() }
    }
    $z.Dispose()
    $latest = @{ version = '3'; url = ([uri]$zip).AbsoluteUri; file = 'Multi-3.zip' }
    # 'old' or 'new' when all 8 files are there with that version and nothing else is; otherwise what is wrong
    function Get-Set($dir) {
        $all = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Where-Object { $_.Name -notin 'addons-folder.txt', 'added-folders.txt' })
        $v = @($all | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw).Trim() -replace '^## Version: ' } | Sort-Object -Unique)
        if ($all.Count -eq 8 -and $v.Count -eq 1 -and @(Get-ChildItem -LiteralPath $dir -Force | Where-Object { $_.Name -notin 'addons-folder.txt', 'added-folders.txt' }).Count -eq 2) { $v[0] } else { "MIXED ($($all.Count) files: $($v -join ', '))" }
    }
    function Reset-Old {
        Get-ChildItem -LiteralPath "$box\AddOns", "$box\app\backups" -Force | Remove-Item -Recurse -Force
        foreach ($f in 'MultiA', 'MultiB') {
            New-Item -ItemType Directory "$box\AddOns\$f\Libs" -Force | Out-Null
            foreach ($n in @("$f.toc") + $files) { [IO.File]::WriteAllText("$box\AddOns\$f\$n", '## Version: old') }
        }
        (Get-Item -LiteralPath "$box\AddOns\MultiA\Libs\deep.lua").IsReadOnly = $true
        $addon.hold = $false
    }
    function Get-Error([scriptblock]$b) { try { & $b | Out-Null; '' } catch { $_.Exception.Message } }
    $bk = "$box\app\backups\2026-01-02_000000"; $good = "$box\app\backups\2026-01-01_000000"
    foreach ($copy in $false, $true) {
        $script:AlwaysCopy = $copy; $how = if ($copy) { 'other drive' } else { 'same drive' }
        foreach ($f in 'MultiA', 'MultiB') { foreach ($n in $files) {
            foreach ($where in 'installed folder', 'download') {
                Reset-Old
                New-Item -ItemType Directory "$good\Other" -Force | Out-Null; 'x' | Set-Content "$good\Other\Other.toc"   # an earlier good backup
                $work = New-WorkFolder
                $dir = if ($where -eq 'download') { (Expand-Release $latest $work | Where-Object Name -eq $f).FullName } else { "$box\AddOns\$f" }
                $lock = [IO.File]::Open("$dir\$n", 'Open', 'Read', 'None')
                try { $msg = Get-Error { Install-Addon $cfg $addon $latest $work $bk } } finally { $lock.Dispose() }
                Assert ($msg -like '*Close WoW*Your old version is still installed.' -and (Get-Set "$box\AddOns") -eq 'old' -and -not (Test-Path $bk) -and (Test-Path "$good\Other\Other.toc")) "$how, update with $f\$n of the $where open: all old, no bad backup"
                Install-Addon $cfg $addon $latest $work $bk | Out-Null
                Assert ((Get-Set "$box\AddOns") -eq 'new' -and (Get-Set $bk) -eq 'old') '   closed, tried again: all new, whole backup'
                Remove-Item $work -Recurse -Force
            }
            foreach ($where in 'installed folder', 'backup') {
                $dir = if ($where -eq 'backup') { "$bk\$f" } else { "$box\AddOns\$f" }
                $lock = [IO.File]::Open("$dir\$n", 'Open', 'Read', 'None')
                try { $msg = Get-Error { Restore-LastBackup $cfg } } finally { $lock.Dispose() }
                Assert ($msg -like '*Close WoW*Nothing was changed and your backup is still there.' -and (Get-Set "$box\AddOns") -eq 'new' -and (Get-Set $bk) -eq 'old' -and -not $addon.hold) "$how, undo with $f\$n of the $where open: all new, backup whole"
            }
            $names = @(Restore-LastBackup $cfg)
            Assert ($names.Count -eq 2 -and (Get-Set "$box\AddOns") -eq 'old' -and -not (Test-Path $bk) -and $addon.hold) '   closed, tried again: all old'
        } }
    }
    $script:AlwaysCopy = $false

    # 4. A real second drive, when this PC has one with room: the same update and Undo with AddOns over there.
    $here = [IO.Path]::GetPathRoot($box)
    $drive = [IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name -ne $here -and $_.AvailableFreeSpace -gt 100MB } | Select-Object -First 1
    if ($drive) {
        $far = Join-Path $drive.Name ('gsu-rb-' + [guid]::NewGuid().ToString('N'))
        try {
            Reset-Old
            New-Item -ItemType Directory $far -ErrorAction Stop | Out-Null
            Copy-Item "$box\AddOns" $far -Recurse; $cfg.addonsPath = "$far\AddOns"; $work = New-WorkFolder
            $lock = [IO.File]::Open("$far\AddOns\MultiB\zzz last.lua", 'Open', 'Read', 'None')
            try { $msg = Get-Error { Install-Addon $cfg $addon $latest $work $bk } } finally { $lock.Dispose() }
            Assert ($msg -like '*Close WoW*' -and (Get-Set "$far\AddOns") -eq 'old' -and -not (Test-Path $bk)) "AddOns on $($drive.Name), file open: update changes nothing"
            Install-Addon $cfg $addon $latest $work $bk | Out-Null
            Assert ((Get-Set "$far\AddOns") -eq 'new' -and (Get-Set $bk) -eq 'old') "AddOns on $($drive.Name): update works"
            $lock = [IO.File]::Open("$far\AddOns\MultiB\aaa first.lua", 'Open', 'Read', 'None')
            try { $msg = Get-Error { Restore-LastBackup $cfg } } finally { $lock.Dispose() }
            Assert ($msg -like '*Nothing was changed*' -and (Get-Set "$far\AddOns") -eq 'new' -and (Get-Set $bk) -eq 'old') "AddOns on $($drive.Name), file open: undo changes nothing"
            Restore-LastBackup $cfg | Out-Null
            Assert ((Get-Set "$far\AddOns") -eq 'old' -and -not (Test-Path $bk)) "AddOns on $($drive.Name): undo works"
            Remove-Item $work -Recurse -Force
        } finally { Remove-Item -LiteralPath $far -Recurse -Force -ErrorAction SilentlyContinue }
    } else { 'skip no second drive on this PC' }

    # 5. Self-update with one program file open: nothing is replaced.
    $self = Join-Path $box 'self'; New-Item -ItemType Directory "$self\art" | Out-Null
    foreach ($n in 'UpdaterCore.ps1', 'VERSION', 'art\icon.png') { [IO.File]::WriteAllText("$self\$n", 'mine') }
    $zip = Join-Path $box 'self.zip'; $z = [IO.Compression.ZipFile]::Open($zip, 'Create')
    foreach ($n in 'UpdaterCore.ps1', 'VERSION', 'art/icon.png') { $w = New-Object IO.StreamWriter($z.CreateEntry("o-r-1/$n").Open()); $w.Write('new'); $w.Dispose() }
    $z.Dispose()
    foreach ($n in 'VERSION', 'art\icon.png') {
        $lock = [IO.File]::Open("$self\$n", 'Open', 'Read', 'Read')
        try { $msg = Get-Error { Install-AppUpdate @{ zip = ([uri]$zip).AbsoluteUri } $self } } finally { $lock.Dispose() }
        $left = @(Get-ChildItem $self -Recurse -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) } | Sort-Object -Unique)
        Assert ($msg -like '*in use*nothing was changed*' -and ($left -join ',') -eq 'mine') "self-update with $n open: nothing changed"
    }
    Install-AppUpdate @{ zip = ([uri]$zip).AbsoluteUri } $self
    $left = @(Get-ChildItem $self -Recurse -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) } | Sort-Object -Unique)
    Assert (($left -join ',') -eq 'new') 'closed, tried again: self-update works'
    'ALL OK'
} finally {
    Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue
}
