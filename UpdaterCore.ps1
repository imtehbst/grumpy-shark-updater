# Shared logic for the WoW addon updater. Dot-sourced by Update-Addons.ps1 (console)
# and Addon-Updater.ps1 (window). Nothing here runs on its own.

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'

$script:Root        = $PSScriptRoot
$script:ConfigPath  = Join-Path $Root 'addons.json'
$script:StatePath   = Join-Path $Root 'state.json'
$script:BackupRoot  = Join-Path $Root 'backups'
$script:Headers     = @{ 'User-Agent' = 'wow-addon-updater' }
$script:KeepBackups = 3

$script:AppVersion = (Get-Content -LiteralPath (Join-Path $Root 'VERSION') -ErrorAction SilentlyContinue | Select-Object -First 1)
$script:AppRepo    = 'imtehbst/grumpy-shark-updater'

# True only on the window's own thread (STA with WinForms loaded) - the console and the background worker never pump.
function Test-UiThread {
    [bool]('System.Windows.Forms.Application' -as [type]) -and [Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA'
}

# Web calls run async and this waits, pumping the window's messages so it never shows "Not responding".
# Errors come out as the original WebException. A site that stops answering for $script:WebTimeoutSec
# (no reply, or a download whose file stops growing) is cancelled with a clear error instead of spinning forever.
$script:WebTimeoutSec = 30
function Wait-Task($task, $client = $null, [string]$file = '') {
    $ui = Test-UiThread
    $quiet = [Diagnostics.Stopwatch]::StartNew(); $size = -1
    while (-not $task.IsCompleted) {
        if ($ui) { [Windows.Forms.Application]::DoEvents() }
        Start-Sleep -Milliseconds 30
        if ($file -and (Test-Path -LiteralPath $file)) {
            $now = (Get-Item -LiteralPath $file).Length
            if ($now -ne $size) { $size = $now; $quiet.Restart() }
        }
        if ($quiet.Elapsed.TotalSeconds -ge $script:WebTimeoutSec) {
            if ($client) { $client.CancelAsync() }
            throw [TimeoutException]"The site stopped answering (waited $($script:WebTimeoutSec) s). Try again later."
        }
    }
    $task.GetAwaiter().GetResult()
}

# Runs slow core work (unzipping thousands of files, moving folders, scanning) on a background thread while the
# window keeps drawing; unzipping alone took 5-14 s per addon with the window frozen. Same process, so objects
# like $config and $state are shared, not copied. Outside the window it just runs the block directly.
$script:Worker = $null
function Invoke-Background([scriptblock]$block, [object[]]$argList = @()) {
    if (-not (Test-UiThread)) { return & $block @argList }
    if (-not $script:Worker) {
        $script:Worker = [runspacefactory]::CreateRunspace()
        $script:Worker.ApartmentState = 'MTA'   # so Test-UiThread is false in there
        $script:Worker.Open()
        $init = [PowerShell]::Create(); $init.Runspace = $script:Worker
        [void]$init.AddScript(". '$((Join-Path $Root 'UpdaterCore.ps1') -replace "'", "''")'; `$ErrorActionPreference = 'Stop'").Invoke()
        $init.Dispose()
    }
    $ps = [PowerShell]::Create(); $ps.Runspace = $script:Worker
    [void]$ps.AddScript($block.ToString())
    foreach ($a in $argList) { [void]$ps.AddArgument($a) }
    try {
        $h = $ps.BeginInvoke()
        while (-not $h.IsCompleted) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 30 }
        try { $ps.EndInvoke($h) }
        catch { throw $(if ($_.Exception.InnerException) { $_.Exception.InnerException } else { $_.Exception }) }
    } finally { $ps.Dispose() }
}

function New-WebClient {
    $w = New-Object Net.WebClient
    $w.Headers['User-Agent'] = $Headers['User-Agent']
    $w.Encoding = [Text.Encoding]::UTF8
    return $w
}

function Get-Json($url) { $c = New-WebClient; Wait-Task $c.DownloadStringTaskAsync($url) $c | ConvertFrom-Json }

function Read-Config {
    # First run on a new PC: start with a blank list (addons.json is personal and not in the download).
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        Write-FileRetry $ConfigPath (@{ addonsPath = ''; flavor = 'forever'; curseforgeGameVersionTypeId = 88568; addons = @() } | ConvertTo-Json)
    }
    try { $c = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json }
    catch {
        $bak = if (Test-Path -LiteralPath "$ConfigPath.bak") { " A copy from before the last save is in addons.json.bak: rename it to addons.json to get your list back." } else { '' }
        throw "addons.json is damaged and can't be read ($($_.Exception.Message.Split([char]10)[0].Trim())).$bak"
    }
    $c.addons = @($c.addons | Where-Object { $_ })   # PS 5.1 reads [] as $null
    return $c
}

# Returns @{ version; url; zip } when GitHub has a newer Grumpy Shark Updater release, else $null. Never throws.
function Get-AppUpdate {
    try {
        $rel = Get-Json "https://api.github.com/repos/$AppRepo/releases/latest"
        $latest = $rel.tag_name -replace '^v', ''
        if ($AppVersion -and [version]$latest -gt [version]$AppVersion) { return @{ version = $latest; url = $rel.html_url; zip = $rel.zipball_url } }
    } catch {}
    return $null
}

# Downloads the release and copies its files over this folder. The release holds only program files, so the
# player's addons.json, state.json, backups and own art are never touched. A git clone (the developer's copy) is skipped.
function Install-AppUpdate($u, $dest = $Root) {
    if (Test-Path -LiteralPath (Join-Path $dest '.git')) { throw 'This copy is a git clone - update it with git pull.' }
    $w = New-WorkFolder
    try {
        $zip = Join-Path $w 'app.zip'
        $c = New-WebClient; $null = Wait-Task $c.DownloadFileTaskAsync($u.zip, $zip) $c $zip
        Assert-SafeZip $zip
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, "$w\x")
        $top = @(Get-ChildItem -LiteralPath "$w\x" -Directory)[0]   # GitHub wraps the files in one owner-repo-sha folder
        if (-not $top -or -not (Test-Path -LiteralPath (Join-Path $top.FullName 'UpdaterCore.ps1'))) { throw "That download isn't Grumpy Shark Updater." }
        Get-ChildItem -LiteralPath $top.FullName -Force | Copy-Item -Destination $dest -Recurse -Force   # each item by its literal path (Copy-Item 'dir\*' reads [ ] in dir as a pattern)
    } finally { Remove-Item -LiteralPath $w -Recurse -Force -ErrorAction SilentlyContinue }
}

# Looks for <WoW>\_forever_\Interface\AddOns via Battle.net's registry entry, then common install spots.
function Find-AddonsPath($flavorDir = '_forever_') {
    $roots = @()
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\Blizzard Entertainment\World of Warcraft', 'HKLM:\SOFTWARE\Blizzard Entertainment\World of Warcraft') {
        $p = (Get-ItemProperty $key -ErrorAction SilentlyContinue).InstallPath
        if ($p) { $roots += (Split-Path $p.TrimEnd('\') -Parent) }   # InstallPath points at a flavor folder like _retail_
    }
    foreach ($d in (Get-PSDrive -PSProvider FileSystem).Root) {
        $roots += "${d}World of Warcraft", "${d}Program Files (x86)\World of Warcraft", "${d}Program Files\World of Warcraft", "${d}Games\World of Warcraft"
    }
    foreach ($r in $roots | Select-Object -Unique) {
        $a = Join-Path $r "$flavorDir\Interface\AddOns"
        if (Test-Path -LiteralPath $a) { return $a }
    }
    return $null
}

function Write-FileRetry($path, $text) {
    # Antivirus/indexer can hold a just-written file for a moment; retry briefly.
    for ($i = 1; $i -le 10; $i++) {
        try { [IO.File]::WriteAllText($path, $text); return }
        catch [IO.IOException] { if ($i -eq 10) { throw }; Start-Sleep -Milliseconds 300 }
    }
}

function Save-Config($config) {
    # keep the last good list so a bad save or hand edit can be undone by renaming addons.json.bak
    if (Test-Path -LiteralPath $ConfigPath) { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak" -Force }
    Write-FileRetry $ConfigPath ($config | ConvertTo-Json -Depth 5)
}

function Read-State {
    $s = @{}
    if (Test-Path -LiteralPath $StatePath) {
        # A damaged file (power cut mid-save) used to stop the window from opening at all, with no message. It only
        # remembers versions, so start blank: the next check reads them from the addons' .toc files again.
        try { (Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $s[$_.Name] = $_.Value } }
        catch { $s = @{} }
    }
    return $s
}

function Save-State($state) { Write-FileRetry $StatePath ($state | ConvertTo-Json) }

function Get-TocVersion($folder) {
    if (-not (Test-Path -LiteralPath $folder)) { return $null }
    $lines = Get-ChildItem -LiteralPath $folder -Filter *.toc -ErrorAction SilentlyContinue |
        Select-String -Pattern '^##\s*Version\s*:' | ForEach-Object { $_.Line.Trim() } | Sort-Object -Unique
    if (-not $lines) { return $null }
    return ($lines -join ' | ')
}

function Test-WowRunning {
    return [bool](Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^Wow(Classic|T|B)?$' })
}

function Get-GithubLatest($config, $addon) {
    # The newest release can be missing its zips for a while (still uploading, or a broken build),
    # so walk back through the newest few full releases and take the first one with a usable zip.
    $rels = @(Get-Json "https://api.github.com/repos/$($addon.repo)/releases?per_page=5" | ForEach-Object { $_ } | Where-Object { -not $_.draft -and -not $_.prerelease })
    $firstError = $null
    foreach ($rel in $rels) {
        try { return Get-GithubAsset $config $addon $rel }
        catch { if (-not $firstError) { $firstError = $_.Exception.Message } }
    }
    if (-not $rels) { throw 'no releases on GitHub' }
    if ($rels.Count -gt 1) { $firstError += " (the $($rels.Count - 1) release(s) before it had none either)" }
    throw $firstError
}

function Get-GithubAsset($config, $addon, $rel) {
    $zips = @($rel.assets | Where-Object { $_.name -like '*.zip' })
    $asset = $null
    if ($addon.assetPattern) {
        $asset = $zips | Where-Object { $_.name -match $addon.assetPattern } | Select-Object -First 1
    } else {
        # Packager-built releases ship a release.json saying which zip suits which game flavor.
        $meta = $rel.assets | Where-Object { $_.name -eq 'release.json' } | Select-Object -First 1
        if ($meta) {
            $info = Get-Json $meta.browser_download_url
            $pick = $info.releases | Where-Object { -not $_.nolib -and ($_.metadata.flavor -contains $config.flavor) } | Select-Object -First 1
            if ($pick) { $asset = $zips | Where-Object { $_.name -eq $pick.filename } | Select-Object -First 1 }
        }
        # No release.json: prefer a zip named for this flavor (e.g. Pawn-2.14.7-Forever.zip), else the only/first zip.
        if (-not $asset) { $asset = $zips | Where-Object { $_.name -match $config.flavor -and $_.name -notmatch 'nolib' } | Select-Object -First 1 }
        if (-not $asset -and $zips.Count -gt 1 -and ($zips.name -match 'classic|wrath|cata|tbc|burningcrusade|pandaria|mists')) {
            throw "release has downloads for other game versions but none named for $($config.flavor)"
        }
        if (-not $asset) { $asset = $zips | Where-Object { $_.name -notmatch 'nolib' } | Select-Object -First 1 }
    }
    if (-not $asset) { throw "no $($config.flavor) zip in release $($rel.tag_name)" }
    return @{ version = $rel.tag_name; url = $asset.browser_download_url; file = $asset.name }
}

function Get-CurseforgeLatest($config, $addon) {
    # The site API ignores a game-version filter, so page through newest-first: busy addons upload many
    # Retail/Classic files between Forever ones (Details: 8 Forever files in its newest 50).
    # shortcut: looks at the newest 200 files only; raise the page count if an addon with a Forever file says it has none.
    $file = $null
    for ($page = 0; $page -lt 4 -and -not $file; $page++) {
        $list = Get-Json "https://www.curseforge.com/api/v1/mods/$($addon.projectId)/files?pageIndex=$page&pageSize=50&sort=dateCreated&sortDescending=true"
        $file = $list.data |
            Where-Object { $_.releaseType -eq 1 -and -not $_.isEarlyAccessContent -and ($_.gameVersionTypeIds -contains [int]$config.curseforgeGameVersionTypeId) } |
            Sort-Object { [datetime]$_.dateCreated } -Descending | Select-Object -First 1
        if (@($list.data).Count -lt 50) { break }
    }
    if (-not $file) { throw "no release file for $($config.flavor) on CurseForge" }
    $version = $file.displayName -replace '\.zip$', ''
    return @{ version = $version; url = "https://www.curseforge.com/api/v1/mods/$($addon.projectId)/files/$($file.id)/download"; file = $file.fileName }
}

# WoWInterface's public API (no key). Forever builds are tagged with game version 1.60.x.
function Get-WowiPrefix($config) { if ($config.wowinterfaceVersionPrefix) { $config.wowinterfaceVersionPrefix } else { '1.60.' } }

function Get-WowiLatest($config, $addon) {
    $d = @(Get-Json "https://api.mmoui.com/v4/game/WOW/filedetails/$($addon.wowiId).json")[0]
    if (-not $d -or -not $d.downloadUri) { throw 'not found on WoWInterface' }
    return @{ version = [string]$d.version; url = $d.downloadUri; file = $d.fileName }
}

# Folder name -> WoWInterface addon, for addons that list a Forever game version. One ~4 MB download per scan.
function Get-WowiForeverMap($config) {
    $map = @{}
    $prefix = Get-WowiPrefix $config
    try { $list = Get-Json 'https://api.mmoui.com/v4/game/WOW/filelist.json' } catch { return $map }
    foreach ($a in $list) {
        if (-not (@($a.gameVersions) | Where-Object { "$_".StartsWith($prefix) })) { continue }
        foreach ($p in @($a.addons)) { if ($p.path -and -not $map[$p.path]) { $map[$p.path] = $a } }
    }
    return $map
}

function Get-Latest($config, $addon) {
    switch ($addon.source) {
        'github'       { Get-GithubLatest $config $addon }
        'wowinterface' { Get-WowiLatest $config $addon }
        default        { Get-CurseforgeLatest $config $addon }
    }
}

function Expand-Release($latest, $work) {
    # The file name comes from a website: keep only the name part so it can't point outside the work folder.
    $name = [IO.Path]::GetFileName([string]$latest.file); if (-not $name) { $name = 'download.zip' }
    # The window keeps one work folder for the whole session, so Update reuses what Check unpacked.
    # Keyed by version too, since some releases reuse the same zip name every time.
    $ver = ([string]$latest.version).Split([IO.Path]::GetInvalidFileNameChars()) -join '_'
    $out = Join-Path $work "$ver~$([IO.Path]::GetFileNameWithoutExtension($name))"
    $zip = "$out.zip"
    # Install moves the unpacked folders out, so an empty cache means "download again".
    if (-not (Test-Path -LiteralPath $out) -or -not (Get-ChildItem -LiteralPath $out -Directory)) {
        $c = New-WebClient; $null = Wait-Task $c.DownloadFileTaskAsync($latest.url, $zip) $c $zip   # its result is an empty value that would join the folder list
        Assert-SafeZip $zip
        try { [IO.Compression.ZipFile]::ExtractToDirectory($zip, $out) }   # 3x faster than Expand-Archive; Assert-SafeZip loaded the assembly
        catch { Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue; throw }   # half unpacked would pass for ready next time
    }
    $folders = @(Get-ChildItem -LiteralPath $out -Directory)
    if (-not $folders) { throw 'download had no addon folders' }
    return $folders
}

# Refuses a zip whose entries climb out of the folder it's unpacked into (..\ or C:\ paths).
function Assert-SafeZip($zip) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $bad = $z.Entries | Where-Object { $_.FullName -match '(^|[\\/])\.\.([\\/]|$)' -or $_.FullName -match '^([\\/]|[A-Za-z]:)' } | Select-Object -First 1
        if ($bad) { throw "download has an unsafe file path: $($bad.FullName)" }
    } finally { $z.Dispose() }
}

# True when an addon that was installed before has none of its folders left (deleted by hand or by another program).
function Test-AddonGone($config, $addon, $known, $latest, $work) {
    $here = { param($names) [bool]($names | Where-Object { Test-Path -LiteralPath (Join-Path $config.addonsPath $_) }) }
    $recorded = @($addon.folders | Where-Object { $_ })
    $dirs = @(@($addon.folder) + $recorded | Where-Object { $_ })
    if (-not $dirs -or -not ($known -or $recorded) -or (& $here $dirs)) { return $false }
    if ($recorded) { return $true }
    # An addon added by link only has a guessed folder name until its first update: ask the release for the real ones.
    return -not (& $here @(Expand-Release $latest $work | ForEach-Object { $_.Name }))
}

# Returns @{ status = 'current' | 'update' | 'missing' | 'error'; latest; folders; message }
# Downloads only when it must (first time an addon is seen, to compare TOC versions).
function Get-AddonStatus($config, $addon, $state, $work) {
    try { $latest = Get-Latest $config $addon }
    catch { return @{ status = 'error'; message = $_.Exception.Message } }

    $known = $state[$addon.name]
    try { $gone = Test-AddonGone $config $addon $known $latest $work }
    catch { return @{ status = 'error'; latest = $latest; message = $_.Exception.Message } }
    if ($gone) {
        return @{ status = 'missing'; latest = $latest; message = "It isn't in your AddOns folder any more, so updates skip it. Put it back to get updates again, or right-click to stop tracking it." }
    }
    if ($known -and $known -eq $latest.version) { return @{ status = 'current'; latest = $latest } }

    if (-not $known) {
        try { $folders = Expand-Release $latest $work }
        catch { return @{ status = 'error'; latest = $latest; message = $_.Exception.Message } }
        $same = $true
        foreach ($f in $folders) {
            $new = Get-TocVersion $f.FullName
            $old = Get-TocVersion (Join-Path $config.addonsPath $f.Name)
            if ($new -and $new -ne $old) { $same = $false; break }
        }
        if ($same) { return @{ status = 'current'; latest = $latest; firstSeen = $true } }
    }
    return @{ status = 'update'; latest = $latest }
}

# Installs one addon's latest release; old folders go into $backup. Returns the folder names.
function Install-Addon($config, $addon, $latest, $work, $backup) {
    $folders = Expand-Release $latest $work
    # If any folder can't go in, put back every folder of this addon swapped so far, so a multi-folder addon
    # (DBM, Questie) is never left mixing new and old versions.
    $done = @()
    try {
        foreach ($f in $folders) {
            $target = Join-Path $config.addonsPath $f.Name
            $saved = Join-Path $backup $f.Name
            $step = @{ target = $target; saved = $saved; from = $f.FullName; moved = $false; placing = $false; placed = $false }
            $done += $step
            if (Test-Path -LiteralPath $target) {
                New-Item -ItemType Directory $backup -Force | Out-Null
                if (Test-Path -LiteralPath $saved) { Remove-Item -LiteralPath $saved -Recurse -Force }
                Move-Item -LiteralPath $target -Destination $saved -ErrorAction Stop
                $step.moved = $true
            }
            $step.placing = $true   # only from here on is whatever sits at $target ours to clear
            Move-Item -LiteralPath $f.FullName -Destination $target -ErrorAction Stop
            $step.placed = $true
        }
    } catch {
        [array]::Reverse($done)
        foreach ($s in $done) {
            # New folders go back to the unpacked copy, or a retry would find it short and install only the rest.
            if ($s.placed) { Move-Item -LiteralPath $s.target -Destination $s.from -ErrorAction SilentlyContinue }
            # A failed Move-Item can leave a partial copy at the target, so clear it before the old one goes back.
            if ($s.placing -and (Test-Path -LiteralPath $s.target)) { Remove-Item -LiteralPath $s.target -Recurse -Force -ErrorAction SilentlyContinue }
            if ($s.moved) { Move-Item -LiteralPath $s.saved -Destination $s.target -ErrorAction SilentlyContinue }
        }
        # An empty backup would count as one of the last few and push out a good one.
        if ((Test-Path -LiteralPath $backup) -and -not (Get-ChildItem -LiteralPath $backup -Force)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
        throw
    }

    # Folders this addon installed last time but no longer ships: move them to the backup too (undo brings them back).
    # Only folders recorded from our own earlier install, and never one another tracked addon claims.
    $new = @($folders.Name)
    $others = @($config.addons | Where-Object { $_.name -ne $addon.name } | ForEach-Object { $_.folder; $_.folders } | Where-Object { $_ })
    foreach ($old in @($addon.folders | Where-Object { $_ })) {
        $path = Join-Path $config.addonsPath $old
        if ($new -notcontains $old -and $others -notcontains $old -and (Test-Path -LiteralPath $path)) {
            New-Item -ItemType Directory $backup -Force | Out-Null
            Move-Item -LiteralPath $path -Destination (Join-Path $backup $old) -Force
        }
    }
    $addon | Add-Member -NotePropertyName folders -NotePropertyValue $new -Force
    Save-Config $config
    return $new
}

function Remove-OldBackups {
    Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending |
        Select-Object -Skip $KeepBackups | Remove-Item -Recurse -Force
}

# Puts the newest backup's folders back. Returns the folder names restored (empty if no backup).
# All or nothing: the current folders are set aside first, and if any folder can't be swapped everything goes back as it was.
function Restore-LastBackup($config) {
    $last = Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $last) { return @() }
    $names = @(); $done = @()
    $aside = Join-Path $Root ('undo-' + [guid]::NewGuid().ToString('N'))   # not in backups: it would count as one
    try {
        foreach ($dir in Get-ChildItem -LiteralPath $last.FullName -Directory) {
            $step = @{ target = (Join-Path $config.addonsPath $dir.Name); aside = (Join-Path $aside $dir.Name); saved = $dir.FullName; moved = $false; placed = $false }
            $done += $step
            if (Test-Path -LiteralPath $step.target) {
                New-Item -ItemType Directory $aside -Force | Out-Null
                Move-Item -LiteralPath $step.target -Destination $step.aside -ErrorAction Stop
                $step.moved = $true
            }
            Move-Item -LiteralPath $step.saved -Destination $step.target -ErrorAction Stop
            $step.placed = $true
            $names += $dir.Name
        }
    } catch {
        $why = $_.Exception.Message
        [array]::Reverse($done)
        foreach ($s in $done) {
            if ($s.placed) { Move-Item -LiteralPath $s.target -Destination $s.saved -ErrorAction SilentlyContinue }
            # Something still at the target? Leave the set-aside copy where it is rather than nest it inside.
            if ($s.moved -and -not (Test-Path -LiteralPath $s.target)) { Move-Item -LiteralPath $s.aside -Destination $s.target -ErrorAction SilentlyContinue }
        }
        if ((Test-Path -LiteralPath $aside) -and (Get-ChildItem -LiteralPath $aside -Force)) { throw "$why Some folders couldn't be put back; they are safe in $aside" }
        Remove-Item -LiteralPath $aside -Force -ErrorAction SilentlyContinue
        throw "$why Nothing was changed and your backup is still there. Close anything using the AddOns folder and try again."
    }
    Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $last.FullName -Recurse -Force
    Remove-Item -LiteralPath $StatePath -ErrorAction SilentlyContinue   # next check re-reads versions from the TOC files
    # Switch the restored addons' updates off, or the next "Update now" reinstalls the version just undone.
    foreach ($a in $config.addons) {
        if (@(@($a.folder) + @($a.folders) | Where-Object { $_ -and $names -contains $_ }).Count) {
            $a | Add-Member -NotePropertyName hold -NotePropertyValue $true -Force
        }
    }
    Save-Config $config
    return $names
}

# ---------- Find my addons ----------

function Get-TocField($folder, $field) {
    # Prefer the Forever .toc (Questie's plain .toc says "game client not supported").
    $hit = Get-ChildItem -LiteralPath $folder -Filter *.toc -ErrorAction SilentlyContinue |
        Sort-Object { $_.Name -notmatch 'forever|camelot' } |
        Select-String -Pattern "^##\s*$([regex]::Escape($field))\s*:\s*(.+)$" | Select-Object -First 1
    if ($hit) { return $hit.Matches[0].Groups[1].Value.Trim() }
}

# "|cff308530Voicepack|r" -> "Voicepack"
function Format-TocTitle($t) { ($t -replace '\|c[0-9a-fA-F]{8}', '' -replace '\|r', '' -replace '\|T[^|]*\|t', '').Trim() }

function Test-CurseforgeHasFlavor($config, $projectId) {
    try { Get-CurseforgeLatest $config @{ projectId = $projectId } | Out-Null; return $true } catch { return $false }
}

# Scans the AddOns folder for addons that aren't tracked yet. Matches folders against known-addons.json
# first (prefers GitHub sources), then any folder whose .toc names a CurseForge project.
# Returns candidates: @{ name; entry (to add to addons.json); folders; available; why }
function Find-NewAddons($config) {
    $known = @()
    $knownPath = Join-Path $Root 'known-addons.json'
    if (Test-Path -LiteralPath $knownPath) { $known = Get-Content -LiteralPath $knownPath -Raw | ConvertFrom-Json; $known = @($known) }   # two steps: PS 5.1 pipes a JSON array as one item

    $trackedNames = @($config.addons | ForEach-Object { $_.name })
    $trackedIds   = @($config.addons | ForEach-Object { $_.projectId; $_.curseId } | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $trackedWowi  = @($config.addons | ForEach-Object { $_.wowiId } | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $trackedDirs  = @($config.addons | ForEach-Object { $_.folder; $_.folders } | Where-Object { $_ })
    $wowi = Get-WowiForeverMap $config

    $found = [ordered]@{}
    if (-not $config.addonsPath) { return @() }   # no AddOns folder picked yet (a bare Get-ChildItem would list the current folder instead)
    foreach ($dir in Get-ChildItem -LiteralPath $config.addonsPath -Directory) {
        if ($trackedDirs -contains $dir.Name) { continue }
        $cid = Get-TocField $dir.FullName 'X-Curse-Project-ID'
        # curseId may be a list: one download can hold folders from several CurseForge projects.
        $k = $known | Where-Object { $_.folder -eq $dir.Name -or ($cid -and (@($_.curseId) | ForEach-Object { [string]$_ }) -contains $cid) } | Select-Object -First 1
        if ($k) {
            if ($trackedNames -contains $k.name -or (@($k.curseId) | Where-Object { $_ -and $trackedIds -contains [string]$_ })) { continue }
            $key = "known:$($k.name)"
            if (-not $found[$key]) { $found[$key] = @{ name = $k.name; entry = $k; folders = @(); available = $true; why = 'known source' } }
        } elseif ($cid) {
            if ($trackedIds -contains $cid) { continue }
            $key = "cf:$cid"
            if (-not $found[$key]) {
                $found[$key] = @{ name = ''; entry = [pscustomobject]@{ source = 'curseforge'; projectId = [int]$cid; folder = $dir.Name }; folders = @(); why = 'CurseForge' }
            }
        } elseif ($wowi[$dir.Name]) {
            $w = $wowi[$dir.Name]
            if ($trackedWowi -contains [string]$w.id) { continue }
            $key = "wowi:$($w.id)"
            if (-not $found[$key]) { $found[$key] = @{ name = $w.title; entry = (New-WowiEntry $w); folders = @(); available = $true; why = 'WoWInterface' } }
        } else { continue }
        $found[$key].folders += $dir.Name
    }

    foreach ($c in $found.Values) {
        if ($c.why -eq 'CurseForge') {
            # Name it after the shortest folder in the group (the main addon, not its plugins).
            $main = $c.folders | Sort-Object Length | Select-Object -First 1
            $title = Format-TocTitle (Get-TocField (Join-Path $config.addonsPath $main) 'Title')
            $c.name = if ($title) { $title } else { $main }
            $c.entry.folder = $main
            $c.available = Test-CurseforgeHasFlavor $config $c.entry.projectId
            # No Forever file on CurseForge? WoWInterface may have one.
            $w = $wowi[$main]
            if (-not $c.available -and $w -and $trackedWowi -notcontains [string]$w.id) {
                $c.name = $w.title; $c.entry = New-WowiEntry $w; $c.available = $true; $c.why = 'WoWInterface'
            }
        }
        $c.entry = [pscustomobject]@{} | Add-Member -PassThru -NotePropertyMembers (@{ name = $c.name; hold = $false } + (ConvertTo-Hash $c.entry))
    }
    return @($found.Values)
}

function New-WowiEntry($w) {
    $main = @($w.addons.path) | Sort-Object Length | Select-Object -First 1
    return [pscustomobject]@{ source = 'wowinterface'; wowiId = [int]$w.id; folder = $main }
}

function ConvertTo-Hash($obj) {
    $h = @{}
    $obj.PSObject.Properties | Where-Object { $_.Name -notin 'name', 'hold' } | ForEach-Object { $h[$_.Name] = $_.Value }
    return $h
}

# Adds a GitHub repo by link (github.com/owner/repo). Returns the new entry, or throws if it has no usable release.
function New-GithubEntry($config, $link) {
    if ($link -notmatch 'github\.com/([^/\s]+)/([^/\s#?]+)') { throw 'That is not a GitHub repo link.' }
    $repo = "$($Matches[1])/$($Matches[2] -replace '\.git$', '')"
    $entry = [pscustomobject]@{ name = ($repo -split '/')[1]; source = 'github'; repo = $repo; folder = ($repo -split '/')[1]; hold = $false }
    try { $latest = Get-GithubLatest $config $entry }
    catch [Net.WebException] { throw "$repo has no published releases to download." }
    if ($latest.file -match $config.flavor) { $entry | Add-Member -NotePropertyName assetPattern -NotePropertyValue "-$($config.flavor)\.zip$" }
    return $entry
}

# Name and folder for a CurseForge project that is already installed: from known-addons.json, else from a
# folder whose .toc names the project. Empty when it isn't installed yet (the first install records the folder).
function Find-CurseforgeFolder($config, $id) {
    $knownPath = Join-Path $Root 'known-addons.json'
    if (Test-Path -LiteralPath $knownPath) {
        $known = Get-Content -LiteralPath $knownPath -Raw | ConvertFrom-Json; $known = @($known)
        $k = $known | Where-Object { [string]$_.projectId -eq [string]$id -or (@($_.curseId) | ForEach-Object { [string]$_ }) -contains [string]$id } | Select-Object -First 1
        if ($k) { return @{ name = $k.name; folder = $k.folder } }
    }
    if ($config.addonsPath -and (Test-Path -LiteralPath $config.addonsPath)) {
        foreach ($dir in Get-ChildItem -LiteralPath $config.addonsPath -Directory | Sort-Object { $_.Name.Length }) {
            if ((Get-TocField $dir.FullName 'X-Curse-Project-ID') -eq [string]$id) {
                $title = Format-TocTitle (Get-TocField $dir.FullName 'Title')
                return @{ name = $(if ($title) { $title } else { $dir.Name }); folder = $dir.Name }
            }
        }
    }
    return @{ name = ''; folder = '' }
}

# Adds a CurseForge addon by page link (curseforge.com/wow/addons/<slug>) or by its Project ID number.
# A link is read for the Project ID the page shows. Throws if it has no Forever release to download.
function New-CurseforgeEntry($config, $text) {
    $id = if ($text -match '^\d+$') { $text }; $slug = ''
    if ($text -match 'curseforge\.com/wow/addons/([\w-]+)') {
        $slug = $Matches[1]
        $c = New-WebClient
        $html = try { Wait-Task $c.DownloadStringTaskAsync("https://www.curseforge.com/wow/addons/$slug") $c } catch { '' }
        if ($html -match 'Project ID\D{0,120}?(\d{3,})') { $id = $Matches[1] }
        if (-not $id) { throw "couldn't read the Project ID from that page. Paste the Project ID number shown on it instead." }
    }
    if (-not $id) { throw 'That is not a CurseForge addon link or Project ID.' }
    $name = if ($slug) { (Get-Culture).TextInfo.ToTitleCase(($slug -replace '-', ' ')) } else { "CurseForge $id" }
    $folder = Find-CurseforgeFolder $config $id
    if ($folder.name) { $name = $folder.name }
    $entry = [pscustomobject]@{ name = $name; source = 'curseforge'; projectId = [int]$id; folder = [string]$folder.folder; hold = $false }
    try { Get-CurseforgeLatest $config $entry | Out-Null }
    catch { throw "$name has no WoW $($config.flavor) release on CurseForge." }
    return $entry
}

function New-WorkFolder {
    # Tidy up folders left behind if the app was ever killed mid-job.
    Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'wow-updater-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    $w = Join-Path $env:TEMP ('wow-updater-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $w | Out-Null
    return $w
}

# "Check when Windows starts": a shortcut in the Startup folder runs a quiet check that only speaks up when
# something new is out (Update-Addons.ps1 -Notify). No scheduled task, so it needs no admin rights.
$script:StartupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'Grumpy Shark addon check.lnk'
function Test-StartupCheck { Test-Path -LiteralPath $StartupLink }
function Set-StartupCheck([bool]$on) {
    if (-not $on) { Remove-Item -LiteralPath $StartupLink -ErrorAction SilentlyContinue; return }
    $s = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLink)
    $s.TargetPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $s.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $Root 'Update-Addons.ps1')`" -Notify"
    $s.WorkingDirectory = $Root
    $s.IconLocation = "$(Join-Path $Root 'art\grumpy-shark.ico'),0"
    $s.WindowStyle = 7
    $s.Save()
}

function New-BackupPath { Join-Path $BackupRoot (Get-Date -Format 'yyyy-MM-dd_HHmmss') }
