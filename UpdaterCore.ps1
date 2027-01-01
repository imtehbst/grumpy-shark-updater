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
        [void]$init.AddScript(". '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $Root 'UpdaterCore.ps1')))'; `$ErrorActionPreference = 'Stop'").Invoke()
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
    # -Encoding UTF8 here and in Read-State: files saved by 1.0.11 and older are UTF-8 with no byte order mark, which 5.1 would read as ANSI.
    try {
        $c = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $c -or -not $c.PSObject.Properties['addons']) { throw 'there is no addon list in it' }   # empty, or null, {} or []
    } catch {
        $bak = if (Test-Path -LiteralPath "$ConfigPath.bak") { " A copy from before the last save is in addons.json.bak: rename it to addons.json to get your list back." } else { '' }
        throw "addons.json is damaged and can't be read ($($_.Exception.Message.Split([char]10)[0].Trim())).$bak"
    }
    $c.addons = @($c.addons | Where-Object { $_ })   # PS 5.1 reads [] as $null
    return $c
}

# Returns @{ version; tag; url; zip } when GitHub has a newer Grumpy Shark Updater release, else $null. Never throws.
function Get-AppUpdate {
    try {
        $rel = Get-Json "https://api.github.com/repos/$AppRepo/releases/latest"
        $latest = $rel.tag_name -replace '^v', ''
        if ($AppVersion -and [version]$latest -gt [version]$AppVersion) { return @{ version = $latest; tag = $rel.tag_name; url = $rel.html_url; zip = $rel.zipball_url } }
    } catch {}
    return $null
}

function Assert-NotInUse($path, $name) {
    if ((Get-Item -LiteralPath $path -Force).IsReadOnly) { return }
    try { [IO.File]::Open($path, 'Open', 'Write', 'ReadWrite').Dispose() }
    catch { throw "$name is in use by another program, so nothing was changed. Close it and try again." }
}

# Runs git in a folder without a console window and returns its output. Throws git's own message if it fails.
function Invoke-Git($dir, [string]$arguments) {
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { throw "This copy is a git clone, but git wasn't found on this PC." }
    $i = New-Object Diagnostics.ProcessStartInfo $git.Path, $arguments
    $i.WorkingDirectory = $dir; $i.UseShellExecute = $false; $i.CreateNoWindow = $true
    $i.RedirectStandardOutput = $true; $i.RedirectStandardError = $true
    $i.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'   # fail instead of waiting for a password nobody can type
    $i.EnvironmentVariables['GIT_CEILING_DIRECTORIES'] = Split-Path $dir -Parent   # never act on a repo further up
    $p = [Diagnostics.Process]::Start($i)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(120000)) { $p.Kill(); throw 'git took too long to answer. Try again later.' }
        if ($p.ExitCode -ne 0) { throw "git said: $(($err.Result.Trim() -split '\s*\n\s*') -join ' ')" }
        return $out.Result
    } finally { $p.Dispose() }
}

# Moves a git clone forward to the release's tag. Fast-forward only: git refuses, and changes nothing, when that would
# overwrite edits or drop commits made in this copy.
function Install-AppUpdateGit($u, $dest) {
    $tag = "refs/tags/$($u.tag)"
    $null = Invoke-Git $dest "fetch --quiet --no-tags origin ${tag}:$tag"
    foreach ($rel in (Invoke-Git $dest "diff --name-only HEAD $tag") -split '\r?\n' | Where-Object { $_ }) {
        $now = Join-Path $dest $rel
        if ([IO.File]::Exists($now)) { Assert-NotInUse $now $rel }
    }
    $null = Invoke-Git $dest "merge --quiet --ff-only $tag"
}

# Downloads the release and copies its files over this folder. The release holds only program files, so the
# player's addons.json, state.json, backups and own art are never touched. A git clone (the developer's copy) is moved
# to the release with git instead, so its history stays right.
function Install-AppUpdate($u, $dest = $Root) {
    if (Test-Path -LiteralPath (Join-Path $dest '.git')) { Install-AppUpdateGit $u $dest; return }
    $w = New-WorkFolder
    try {
        $zip = Join-Path $w 'app.zip'
        $c = New-WebClient; $null = Wait-Task $c.DownloadFileTaskAsync($u.zip, $zip) $c $zip
        Assert-SafeZip $zip
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, "$w\x")
        $top = @(Get-ChildItem -LiteralPath "$w\x" -Directory)[0]   # GitHub wraps the files in one owner-repo-sha folder
        if (-not $top -or -not (Test-Path -LiteralPath (Join-Path $top.FullName 'UpdaterCore.ps1'))) { throw "That download isn't Grumpy Shark Updater." }
        # All or nothing here too: stop before the first file if one is in use, and keep the old files to put back if copying fails.
        $old = Join-Path $w 'old'; $files = @(Get-ChildItem -LiteralPath $top.FullName -Recurse -File -Force)
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($top.FullName.Length + 1); $now = Join-Path $dest $rel
            if (-not [IO.File]::Exists($now)) { continue }
            Assert-NotInUse $now $rel
            $copy = Join-Path $old $rel
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($copy))
            [IO.File]::Copy($now, $copy)
        }
        # Each item by its literal path (Copy-Item 'dir\*' reads [ ] in dir as a pattern). VERSION last: cut off before it, the update is offered again.
        try { Get-ChildItem -LiteralPath $top.FullName -Force | Sort-Object { $_.Name -eq 'VERSION' } | Copy-Item -Destination $dest -Recurse -Force -ErrorAction Stop }
        catch {
            $why = $_.Exception.Message; $back = $true
            if (Test-Path -LiteralPath $old) {
                foreach ($x in Get-ChildItem -LiteralPath $old -Force) { try { Copy-Item -LiteralPath $x.FullName -Destination $dest -Recurse -Force -ErrorAction Stop } catch { $back = $false } }
            }
            throw "$why $(if ($back) { 'The old version was put back.' } else { "Some files couldn't be put back, so download the updater again and unzip it over this folder." })"
        }
    } finally { Remove-Item -LiteralPath $w -Recurse -Force -ErrorAction SilentlyContinue }
}

# Looks for <WoW>\_forever_\Interface\AddOns via Battle.net's registry entry, then common install spots.
function Find-AddonsPath($flavorDir = '_forever_') {
    $roots = @()
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\Blizzard Entertainment\World of Warcraft', 'HKLM:\SOFTWARE\Blizzard Entertainment\World of Warcraft') {
        $p = (Get-ItemProperty $key -ErrorAction SilentlyContinue).InstallPath
        if ($p) { $roots += $p.TrimEnd('\') -replace '\\[^\\]*$' }   # InstallPath points at a flavor folder like _retail_
    }
    foreach ($d in (Get-PSDrive -PSProvider FileSystem).Root) {
        $roots += "${d}World of Warcraft", "${d}Program Files (x86)\World of Warcraft", "${d}Program Files\World of Warcraft", "${d}Games\World of Warcraft"
    }
    foreach ($r in $roots | Select-Object -Unique) {
        $a = "$($r.TrimEnd('\'))\$flavorDir\Interface\AddOns"   # not Join-Path: that is an error when the drive isn't there (unplugged), and the window then never opens
        if (Test-Path -LiteralPath $a) { return $a }
    }
    return $null
}

# The game folder (like _retail_) a path's addons belong to, when that isn't WoW Forever. Nothing for any other layout.
function Get-OtherGame($path) {
    if ("$path" -match '[\\/](_[^\\/]+_)[\\/]+Interface[\\/]+AddOns[\\/]*$' -and $Matches[1] -ne '_forever_') { $Matches[1] }
}

function Write-FileRetry($path, $text) {
    # Antivirus/indexer can hold a just-written file for a moment; retry briefly.
    for ($i = 1; $i -le 10; $i++) {
        # With a byte order mark: without one, Windows PowerShell 5.1 reads the file back as ANSI and garbles letters like e-acute in a folder or addon name.
        try { [IO.File]::WriteAllText($path, $text, [Text.Encoding]::UTF8); return }
        catch [IO.IOException] { if ($i -eq 10) { throw }; Start-Sleep -Milliseconds 300 }
    }
}

function Save-Config($config) {
    # keep the last good list so a bad save or hand edit can be undone by renaming addons.json.bak
    # (only a list that can be read: one left damaged by a save that was cut short, such as on a full disk, must not replace the good copy)
    # Nor may an empty list replace it: with addons.json deleted, the app starts a blank one and saves it again right away.
    $good = try {
        $was = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $was.PSObject.Properties['addons'] -and (@($was.addons | Where-Object { $_ }).Count -or -not (Test-Path -LiteralPath "$ConfigPath.bak"))
    } catch { $false }
    if ($good) { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak" -Force }
    Write-FileRetry $ConfigPath ($config | ConvertTo-Json -Depth 5)
}

# Saves these settings (one or more names) of these addons. The window is the only one open, so its list is the newest. The text version and the sign-in
# check can run beside it: they put just their own change into the list as it is on disk now, or they'd undo what the window saved.
$script:RereadList = $false
function Save-AddonSetting($config, $addons, $fields) {
    if (-not $script:RereadList) { Save-Config $config; return }
    for ($i = 1; $true; $i++) {   # the window may be halfway through saving it
        try { $now = Read-Config; break } catch { if ($i -ge 5) { throw }; Start-Sleep -Milliseconds 300 }
    }
    foreach ($a in $addons) {
        foreach ($x in $now.addons | Where-Object { $_.name -eq $a.name }) {
            foreach ($field in $fields | Where-Object { $a.PSObject.Properties[$_] }) { $x | Add-Member -NotePropertyName $field -NotePropertyValue $a.$field -Force }
        }
    }
    Save-Config $now
}

function Read-State {
    $s = @{}
    if (Test-Path -LiteralPath $StatePath) {
        # A damaged file (power cut mid-save) used to stop the window from opening at all, with no message. It only
        # remembers versions, so start blank: the next check reads them from the addons' .toc files again.
        try { (Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $s[$_.Name] = $_.Value } }
        catch { $s = @{} }
    }
    return $s
}

function Save-State($state) { Write-FileRetry $StatePath ($state | ConvertTo-Json) }

# Forgets an addon's remembered version, so the next check reads it from the .toc files. Never throws: at worst the old version shows.
function Clear-Version($name, $state) {
    if ($state) { $state.Remove($name) }
    try { $s = Read-State; if ($s.ContainsKey($name)) { $s.Remove($name); Save-State $s } } catch { }
}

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
# $null when WoWInterface couldn't be reached.
function Get-WowiForeverMap($config) {
    $map = @{}
    $prefix = Get-WowiPrefix $config
    try { $list = Get-Json 'https://api.mmoui.com/v4/game/WOW/filelist.json' } catch { return $null }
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
    [void][IO.Directory]::CreateDirectory((Get-FullPath $work))   # another updater's tidy-up may have deleted it if this window was open for over a day
    # Install moves the unpacked folders out, so any folder missing here means "download again". Handing out the rest
    # would pass the missing ones off as no longer part of the addon.
    Repair-Leftovers $out
    # Single files too: Windows and cleanup tools delete old files from TEMP, and unpacked ones carry the author's dates.
    if (-not (Test-Path -LiteralPath $out) -or -not (Test-Path -LiteralPath $zip) -or -not (Test-Unpacked $zip $out)) {
        Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
        $c = New-WebClient; $null = Wait-Task $c.DownloadFileTaskAsync($latest.url, $zip) $c $zip   # its result is an empty value that would join the folder list
        Assert-SafeZip $zip
        try { [IO.Compression.ZipFile]::ExtractToDirectory($zip, $out) }   # 3x faster than Expand-Archive; Assert-SafeZip loaded the assembly
        catch { Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue; throw }   # half unpacked would pass for ready next time
    }
    $folders = @(Get-AddonDirs $out)
    # WoW only loads a folder with a .toc in it. With none at all the release was packed wrongly (one folder too deep, or loose
    # files): installing it would swap a working addon for something WoW can't see.
    if (-not ($folders | Where-Object { Get-ChildItem -LiteralPath $_.FullName -Filter *.toc })) { throw 'download had no addon folders' }
    return $folders
}

# True when every file and folder in the zip is there in $dir.
function Test-Unpacked($zip, $dir) {
    $dir = Get-FullPath $dir
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        foreach ($e in $z.Entries) {
            $p = [IO.Path]::Combine($dir, $e.FullName)
            if (-not ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p))) { return $false }
        }
        return $true
    } finally { $z.Dispose() }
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
    if (-not $dirs -or -not $known -or (& $here $dirs)) { return $false }
    if ($recorded) { return $true }
    # An addon added by link only has a guessed folder name until its first update: ask the release for the real ones.
    return -not (& $here @(Expand-Release $latest $work | ForEach-Object { $_.Name }))
}

# Returns @{ status = 'current' | 'update' | 'missing' | 'error'; latest; folders; message }
# Downloads only when it must (first time an addon is seen, to compare TOC versions).
# -LookOnly (a dry run): leaves cut-off work as it is.
function Get-AddonStatus($config, $addon, $state, $work, [switch]$LookOnly) {
    try { if (-not $LookOnly) { Assert-Finished (Repair-Unfinished $config $state) $addon } }   # first, so a cut-off addon is whole before it's judged
    catch { return @{ status = 'error'; message = $_.Exception.Message } }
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
            # Not there at all counts as different too, or an addon with no version in its .toc is called up to date without ever being installed.
            if (($new -and $new -ne $old) -or -not (Test-Path -LiteralPath (Join-Path $config.addonsPath $f.Name))) { $same = $false; break }
        }
        if ($same) { return @{ status = 'current'; latest = $latest; firstSeen = $true } }
    }
    return @{ status = 'update'; latest = $latest }
}

# ---------- moving addon folders ----------
# Move-Item must not be used on addon folders: when a file inside is open it moves the others one by one and stops,
# leaving the folder split in two. Move-Folder either moves the whole folder or changes nothing.
#
# While it works, folders can carry a side name next to where they belong. WoW ignores those (it only loads a folder
# holding a .toc of the same name) and so does the updater; Repair-Leftovers tidies up any that stay behind:
#   .gsu-k<process>-<id>~<name>   the whole folder <name>, on its way out: put back if <name> is missing
#   .gsu-d<process>-<id>          junk: a copy that isn't finished, or an old folder being deleted
$script:SidePattern = '.gsu-*'
$script:MoveTries   = 10       # antivirus can hold just-written files for a moment: 10 tries, 3 s in all
$script:AlwaysCopy  = $false   # tests only: act as if every move goes to another drive

# .NET has its own idea of the current folder, so it gets full paths only.
function Get-FullPath($path) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path).TrimEnd('\', '/') }

function New-SideName($dir, $name = '') {
    $id = "$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 6)
    Join-Path $dir $(if ($name) { ".gsu-k$id~$name" } else { ".gsu-d$id" })
}

# Every folder rename goes through here. Windows does it in one step: if any file inside is open it fails with nothing moved.
function Rename-Folder($from, $to) { [IO.Directory]::Move($from, $to) }

function Rename-FolderRetry($from, $to) {
    for ($i = 1; $true; $i++) {
        try { Rename-Folder $from $to; return }
        catch { if ($i -ge $script:MoveTries) { throw }; Start-Sleep -Milliseconds 300 }
    }
}

function Test-FolderLink($info) {
    ($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -and (Get-Item -LiteralPath $info.FullName -Force).LinkType -in 'Junction', 'SymbolicLink'
}

# Copies a folder's contents, hidden and read-only files included. Any problem is an error.
function Copy-FolderTree([string]$from, [string]$to) {
    if (Test-FolderLink (New-Object IO.DirectoryInfo $from)) { throw "$(Split-Path $from -Leaf) is a link to another folder, and links can't be moved to another drive." }
    [void][IO.Directory]::CreateDirectory($to)
    foreach ($x in (New-Object IO.DirectoryInfo $from).GetFileSystemInfos()) {
        $dest = Join-Path $to $x.Name
        if ($x -is [IO.DirectoryInfo]) { Copy-FolderTree $x.FullName $dest } else { [IO.File]::Copy($x.FullName, $dest) }
    }
}

# One line per file (path and size) and folder, to compare a copy with its original.
function Get-FolderTree([string]$dir, [string]$at = '') {
    foreach ($x in (New-Object IO.DirectoryInfo $dir).GetFileSystemInfos() | Sort-Object Name) {
        if ($x -is [IO.DirectoryInfo]) { "$at$($x.Name)/"; Get-FolderTree $x.FullName "$at$($x.Name)/" } else { "$at$($x.Name) $($x.Length)" }
    }
}

# Moves a folder, to another drive too. If it throws, the folder is still whole at $from and nothing is at $to.
# (Only if even the way back is blocked does it stay under its side name; the error then says where.)
function Move-Folder([string]$from, [string]$to) {
    $from = Get-FullPath $from; $to = Get-FullPath $to
    $name = Split-Path $from -Leaf; $fromDir = [IO.Path]::GetDirectoryName($from); $toDir = [IO.Path]::GetDirectoryName($to)
    if (-not [IO.Directory]::Exists($from)) { throw "The folder $from isn't there." }
    if (-not [IO.Directory]::Exists($toDir)) { throw "The folder $toDir isn't there." }
    if (Test-Path -LiteralPath $to) { throw "$to is already there." }

    if (-not $script:AlwaysCopy) { try { Rename-Folder $from $to; return } catch { } }   # in use, or another drive: the next step tells which

    # Step aside on the same drive first. A file in use stops it here, before anything is copied.
    $keep = New-SideName $fromDir $name
    try { Rename-FolderRetry $from $keep }
    catch { throw "$name couldn't be moved, most likely because a file in it is open in another program. Close WoW and anything else using it, then try again. (Windows says: $($_.Exception.GetBaseException().Message))" }
    $part = New-SideName $toDir
    try {
        Copy-FolderTree $keep $part
        if ((@(Get-FolderTree $keep) -join "`n") -cne (@(Get-FolderTree $part) -join "`n")) { throw 'the copy came out different from the original.' }
        Rename-FolderRetry $part $to
    } catch {
        $why = "$name couldn't be copied to ${toDir}: $($_.Exception.GetBaseException().Message)"
        Remove-Item -LiteralPath $part -Recurse -Force -ErrorAction SilentlyContinue
        try { Rename-FolderRetry $keep $from } catch { throw "$why It is whole, but is now called $keep" }
        throw $why
    }
    Remove-Folder $keep
}

# Deletes a folder. It gets a junk name first, so one that can't be deleted completely never passes for an addon or a backup.
# Never throws: what stays behind is only junk.
function Remove-Folder($path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    $path = Get-FullPath $path
    $junk = New-SideName ([IO.Path]::GetDirectoryName($path))
    try { Rename-FolderRetry $path $junk } catch { return }
    Remove-Item -LiteralPath $junk -Recurse -Force -ErrorAction SilentlyContinue
}

# Tidies side names left in $dir by a crash or a locked file. Leaves those of another updater that is running now.
function Repair-Leftovers($dir) {
    foreach ($d in @(Get-ChildItem -LiteralPath $dir -Directory -Force -Filter $script:SidePattern -ErrorAction SilentlyContinue)) {
        if ($d.Name -notmatch '^\.gsu-[kd](\d+)-[0-9a-f]+(~(.+))?$') { continue }
        $name = $Matches[3]; $owner = [int]$Matches[1]
        if ($owner -ne $PID -and (Get-Process -Id $owner -ErrorAction SilentlyContinue).ProcessName -match 'powershell|pwsh') { continue }
        if ($name -and -not (Test-Path -LiteralPath (Join-Path $dir $name))) {
            try { Rename-Folder $d.FullName (Join-Path $d.Parent.FullName $name) } catch { }
        } elseif ($name) { Remove-Folder $d.FullName }
        else { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# The addon folders in $dir, without side names.
function Get-AddonDirs($dir) { Get-ChildItem -LiteralPath $dir -Directory | Where-Object { $_.Name -notlike $script:SidePattern } }

# True when there is any file in $dir. A folder that can't be read counts as having files, so it is never taken for empty.
function Test-HasFiles($dir, $except = @()) {
    try { $e = [IO.Directory]::EnumerateFiles((Get-FullPath $dir), '*', 'AllDirectories').GetEnumerator(); try { while ($e.MoveNext()) { if ($except -notcontains $e.Current) { return $true } }; return $false } finally { $e.Dispose() } }   # closed at once: an open listing blocks renaming the folder
    catch { return $true }
}

# ---------- updates and undos that were cut off ----------
# While an update or Undo moves folders, the backup holds a note of them: unfinished-<id>.json. It is written before the first
# move, kept open (locked) while the work runs, and deleted once everything is in place or everything is back.
# A note nobody has open was left by a crash, a power cut or a folder that got stuck; Repair-Unfinished sorts it out.
$script:NotePattern = 'unfinished-*.json'

function Get-Notes($backup) { Get-ChildItem -LiteralPath $backup -Filter $script:NotePattern -File -ErrorAction SilentlyContinue }

# The versions are how Repair-Unfinished tells our own half-done folders from ones someone else installed since.
function Get-NoteVersion($dir) { try { "$(Get-TocVersion $dir)" } catch { '' } }   # in use: the move will say so

# $folders: name, saved (its name in the backup), had (was in AddOns before), new (this work puts a folder in), old/now (version saved / replacing it)
function New-Note($backup, $kind, $config, $addon, $folders) {
    $path = Join-Path $backup ('unfinished-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
    $file = [IO.File]::Open($path, 'CreateNew', 'ReadWrite', 'None')
    try {
        $b = [Text.Encoding]::UTF8.GetBytes((@{ kind = $kind; addon = $addon; addonsPath = (Get-FullPath $config.addonsPath); folders = @($folders) } | ConvertTo-Json -Depth 4))
        $file.Write($b, 0, $b.Length); $file.Flush($true)   # on the disk before anything moves
    } catch { $file.Dispose(); throw }
    return $file
}

function Close-Note($file, [bool]$done) {
    if (-not $file) { return }
    $path = $file.Name; $file.Dispose()
    if (-not $done) { return }
    for ($i = 1; $i -le 10; $i++) { try { [IO.File]::Delete($path); return } catch { Start-Sleep -Milliseconds 300 } }   # a note that stays is harmless
}

# Each backup remembers which AddOns folder it came from, so Undo never puts it into another one (Change folder).
$script:FromFile = 'addons-folder.txt'

function Save-BackupFolder($backup, $config) {
    $f = Join-Path $backup $script:FromFile
    if (-not (Test-Path -LiteralPath $f)) { [IO.File]::WriteAllText((Get-FullPath $f), (Get-FullPath $config.addonsPath), (New-Object Text.UTF8Encoding $true)) }
}

# The AddOns folder a backup came from, if it isn't the one in use now. Backups from 1.0.11 and older don't say: nothing.
function Get-OtherFolder($backup, $config) {
    $f = Join-Path $backup $script:FromFile
    if (-not (Test-Path -LiteralPath $f)) { return }
    $from = [IO.File]::ReadAllText((Get-FullPath $f)).Replace([string][char]0, '').Trim()   # a power cut can leave a file of only zeros: same as not saying
    if ($from -and $from -ne (Get-FullPath $config.addonsPath)) { $from }
}

# Folders an update adds have no old version, so Undo leaves them where they are. The backup remembers them, so Undo can say so.
# It also remembers which folders were the addon's own before the update, so that Undo can put its list of folders back (Set-Undone).
# One line of JSON per updated addon whose folders changed: its name, the folders that were there (had), those of them that were
# its own (the rest are the player's or another addon's, overwritten by the update), the folders the update added.
$script:AddedFile = 'added-folders.txt'

function Save-AddedFolders($backup, $addon, $steps) {
    $had = @($steps | Where-Object { $_.had } | ForEach-Object { $_.name }); $added = @($steps | Where-Object { $_.from -and -not $_.had } | ForEach-Object { $_.name })
    $mine = @($addon.folder) + @($addon.folders); $own = @($had | Where-Object { $mine -contains $_ })
    if (-not $had -or -not ($added -or $own.Count -lt $had.Count -or ($steps | Where-Object { $_.had -and -not $_.from }))) { return }   # nothing to undo, or the same folders as before
    try { [IO.File]::AppendAllText((Get-FullPath (Join-Path $backup $script:AddedFile)), (@{ addon = $addon.name; had = $had; own = $own; added = $added } | ConvertTo-Json -Compress) + "`r`n", [Text.Encoding]::UTF8) }
    catch { }   # only a hint: never in the way of an update
}

# What to tell after an undo of $names: folders that update added, still there, and not part of another addon on the list.
function Get-AddedLeft($backup, $config, $names) {
    $f = Join-Path $backup $script:AddedFile
    if (-not (Test-Path -LiteralPath $f)) { return }
    $left = foreach ($line in [IO.File]::ReadAllLines((Get-FullPath $f))) {
        try { $r = $line | ConvertFrom-Json } catch { continue }
        if (-not (@($r.had) | Where-Object { $names -contains $_ })) { continue }
        $others = @($config.addons | Where-Object { $_.name -ne $r.addon } | ForEach-Object { $_.folder; $_.folders } | Where-Object { $_ })
        @($r.added) | Where-Object { $_ -and $names -notcontains $_ -and $others -notcontains $_ -and (Test-Path -LiteralPath (Join-Path $config.addonsPath $_)) }
    }
    $left | Select-Object -Unique | ForEach-Object { "$_ was added by that update and is still there. Remove it if the addon misbehaves." }
}

# A backup with nothing in it would count as one of the last few and push out a good one.
function Remove-EmptyBackup($backup) {
    if (-not (Test-Path -LiteralPath $backup) -or (Get-Notes $backup)) { return }
    if (-not (Get-AddonDirs $backup | Where-Object { Test-HasFiles $_.FullName })) { Remove-Folder $backup }
}

# Takes the current folders out and puts the saved ones in (a step without a saved one is only taken out). $dir is the AddOns folder.
# All or nothing: if any folder can't be swapped everything goes back; steps still 'moved' or 'placed' after an error couldn't.
function Switch-Folders($dir, $steps) {
    foreach ($s in $steps) {
        $s.target = Join-Path $dir $s.name; $s.had = Test-Path -LiteralPath $s.target; $s.moved = $false; $s.placed = $false
        # Set aside next to where it was: same drive, so nothing needs copying.
        $s.aside = New-SideName $dir $(if ($s.saved) { $s.name })
    }
    try {
        foreach ($s in $steps | Where-Object { $_.had }) { Move-Folder $s.target $s.aside; $s.moved = $true }
        foreach ($s in $steps | Where-Object { $_.saved }) { Move-Folder $s.saved $s.target; $s.placed = $true }
    } catch {
        $why = $_.Exception.Message
        foreach ($s in $steps | Where-Object { $_.placed }) { try { Move-Folder $s.target $s.saved; $s.placed = $false } catch { } }
        foreach ($s in $steps | Where-Object { $_.moved -and -not $_.placed }) { try { Move-Folder $s.aside $s.target; $s.moved = $false } catch { } }
        foreach ($d in @($steps | Where-Object { $_.saved } | ForEach-Object { Split-Path $_.saved -Parent } | Sort-Object -Unique)) { Repair-Leftovers $d }
        Repair-Leftovers $dir
        foreach ($s in $steps | Where-Object { -not $_.placed -and (Test-Path -LiteralPath $_.target) }) { $s.moved = $false }
        $old  = @($steps | Where-Object { $_.placed })
        $lost = @($steps | Where-Object { $_.moved -and -not $_.placed })
        if (-not $old -and -not $lost) { throw "$why Nothing was changed and your backup is still there." }
        if ($old) { $why += " These folders are on the old version now: $($old.name -join ', ')." }
        foreach ($s in $lost) {
            $why += " $($s.name) couldn't be put back"
            $side = Get-ChildItem -LiteralPath $dir -Directory -Force -Filter ".gsu-k*~$($s.name)" -ErrorAction SilentlyContinue | Select-Object -First 1
            $why += if ($side) { "; it is safe in $($side.FullName)." } else { '.' }
        }
        throw "$why Close WoW, then click Check for updates to finish the undo."
    }
    foreach ($s in $steps | Where-Object { $_.moved }) { Remove-Folder $s.aside }
}

# After an undo: forget the versions, and switch the restored addons' updates off, or the next "Update now" reinstalls the version just undone.
# $backup: where the folders came from. Each addon's list of folders goes back too: one the undone update took out is the addon's again, or the
# next update would leave it behind; one the update only overwrote (the player's, or another addon's) isn't, or the next update could take it out.
function Set-Undone($config, $names, $state, $backup) {
    Remove-Item -LiteralPath $StatePath -ErrorAction SilentlyContinue   # next check re-reads versions from the TOC files
    if ($state) { $state.Clear() }
    $off = @($config.addons | Where-Object { @(@($_.folder) + @($_.folders) | Where-Object { $_ -and $names -contains $_ }).Count })
    foreach ($a in $off) { $a | Add-Member -NotePropertyName hold -NotePropertyValue $true -Force }
    $f = if ($backup) { Join-Path $backup $script:AddedFile }
    if ($f -and (Test-Path -LiteralPath $f)) {
        foreach ($line in [IO.File]::ReadAllLines((Get-FullPath $f))) {
            try { $r = $line | ConvertFrom-Json } catch { continue }
            if (-not $r -or -not $r.PSObject.Properties['own']) { continue }   # can't tell whose they were: leave the list as it is
            foreach ($a in $off | Where-Object { $_.name -eq $r.addon }) {
                $own = @($r.own | Where-Object { $_ -and $names -contains $_ })
                $keep = @($a.folders | Where-Object { $_ -and ($names -notcontains $_ -or $r.had -notcontains $_ -or $own -contains $_) })
                $a | Add-Member -NotePropertyName folders -NotePropertyValue @($keep + @($own | Where-Object { $keep -notcontains $_ })) -Force
            }
        }
    }
    Save-AddonSetting $config $off 'hold', 'folders'   # in one save: cut off between two, the addon might not be found here again
}

# Sorts out work that was cut off: a half-done update goes back to the old version, a half-done undo is finished. Never throws.
# A file in use leaves that one as it is, for the next check. Returns @{ fixed; where = folders put right, and their backups;
# stuck = folders (and addons) still to do; away = backups whose AddOns folder is gone while another one is in use now (WoW moved,
# or its drive is unplugged): their note stays, but it must not hold up the folder in use; busy = another updater is moving folders right now }.
function Repair-Unfinished($config, $state) {
    $r = @{ fixed = @(); where = @(); stuck = @(); away = @(); busy = $false }
    if (-not $config.addonsPath) { return $r }
    Repair-Leftovers $config.addonsPath
    $tries = $script:MoveTries; $script:MoveTries = 1   # this runs for every addon in a check: don't wait for a file in use
    try {
        foreach ($n in @(Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike $script:SidePattern } | ForEach-Object { Get-Notes $_.FullName })) {
            try { $file = [IO.File]::Open($n.FullName, 'Open', 'ReadWrite', 'None') }
            catch { if (Test-Path -LiteralPath $n.FullName) { $r.busy = $true }; continue }
            $done = $false; $note = $null; $backup = $n.DirectoryName
            try {
                $text = (New-Object IO.StreamReader $file).ReadToEnd()
                try { $note = $text | ConvertFrom-Json } catch { }
                if ($note.addonsPath) { $fixed = @(Repair-Note $note $backup $config $state); if ($fixed) { $r.fixed += $fixed; $r.where += $backup } }
                $done = $true   # no readable note: it was cut off before the first move
            } catch {
                if ($note.addonsPath -and -not (Test-Path -LiteralPath $note.addonsPath) -and (Test-Path -LiteralPath $config.addonsPath)) { $r.away += $backup }
                else { $r.stuck += @($note.folders.name) + $note.addon }
            }
            finally { Close-Note $file $done }
            if ($done) { Remove-EmptyBackup $backup }
        }
    } finally { $script:MoveTries = $tries }
    return $r
}

# True when an update or undo was cut off (or another updater is busy with one). Changes nothing.
function Test-Unfinished($config) {
    [bool](@(Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-Notes $_.FullName }) +
        @(Get-ChildItem -LiteralPath $config.addonsPath -Directory -Force -Filter '.gsu-k*' -ErrorAction SilentlyContinue))
}

# Sorts out one note; returns the folders it put right. Throws when it couldn't, with nothing changed.
function Repair-Note($note, $backup, $config, $state) {
    $dir = $note.addonsPath
    if (-not (Test-Path -LiteralPath $dir)) { throw 'The AddOns folder is not there now.' }
    Repair-Leftovers $dir; Repair-Leftovers $backup
    $folders = @(foreach ($f in $note.folders) {
        $target = Join-Path $dir $f.name; $saved = Join-Path $backup $f.saved
        $x = @{ name = $f.name; had = $f.had; new = $f.new; now = $f.now; here = (Test-Path -LiteralPath $target); saved = $(if (Test-Path -LiteralPath $saved) { $saved }) }
        if ($x.here) {
            $v = "$(Get-TocVersion $target)"
            # Neither the old version nor the one we were putting in: someone installed it since. Hands off.
            if ($v -cne $f.old -and ($v -cne $f.now -or ($f.had -and -not $x.saved))) { return }
            $x.ours = $f.new -and $v -ceq $f.now
        }
        $x
    })
    if ($note.kind -eq 'update') {
        # Everything out and everything in: only the note was left to delete, and maybe the new version to remember.
        if (-not ($folders | Where-Object { ($_.new -and -not $_.ours) -or ($_.had -and -not $_.saved) })) { Clear-Version $note.addon $state; return }
        $steps = @($folders | Where-Object { $_.saved -or ($_.ours -and -not $_.had) })
    } else { $steps = @($folders | Where-Object { $_.saved }) }
    if ($steps) { Switch-Folders $dir $steps }
    if ($note.kind -eq 'undo') { $steps = $folders; Set-Undone $config @($folders.name) $state $backup }
    $steps | ForEach-Object { $_.name }
}

function Assert-Finished($left, $addon, $names) {
    if ($left.busy) { throw 'Another updater window is moving addon folders right now. Try again when it is done.' }
    $mine = @($addon.name) + @($addon.folder) + @($addon.folders) + @($names)
    if ($left.stuck | Where-Object { $_ -and $mine -contains $_ }) { throw "An update or undo was cut off here, and it can't be put right while a file is open. Close WoW and anything else using the addon, then check again." }
}

# Installs one addon's latest release; old folders go into $backup. Returns the folder names.
# All or nothing: every old folder is moved out before any new one goes in, and if one can't be moved everything goes back,
# so a multi-folder addon (DBM, Questie) is never left mixing new and old versions.
function Install-Addon($config, $addon, $latest, $work, $backup) {
    $folders = Expand-Release $latest $work
    $new = @($folders.Name)
    Assert-Finished (Repair-Unfinished $config) $addon $new
    $steps = @(foreach ($f in $folders) { @{ name = $f.Name; from = $f.FullName } })
    # Folders this addon installed last time but no longer ships go to the backup too (undo brings them back).
    # Only folders recorded from our own earlier install, and never one another tracked addon claims.
    $others = @($config.addons | Where-Object { $_.name -ne $addon.name } | ForEach-Object { $_.folder; $_.folders } | Where-Object { $_ })
    foreach ($old in @($addon.folders | Where-Object { $_ })) {
        if ($new -notcontains $old -and $others -notcontains $old) { $steps += @{ name = $old; from = $null } }
    }
    foreach ($s in $steps) {
        $s.target = Join-Path $config.addonsPath $s.name; $s.saved = Join-Path $backup $s.name; $s.moved = $false; $s.placed = $false
        $s.had = Test-Path -LiteralPath $s.target
        # Already backed up in this same update (two addons sharing a folder)? That one is the version to keep.
        # The other one is kept only until this addon is done, under a name that nothing takes for a backup.
        $s.extra = Test-Path -LiteralPath $s.saved
        if ($s.extra) { $s.saved = Join-Path $backup ('.gsu-r' + [guid]::NewGuid().ToString('N')) }
    }
    $note = $null
    try {
        New-Item -ItemType Directory $backup -Force | Out-Null
        Save-BackupFolder $backup $config
        $note = New-Note $backup 'update' $config $addon.name @(foreach ($s in $steps) {
            @{ name = $s.name; saved = (Split-Path $s.saved -Leaf); had = $s.had; new = [bool]$s.from; old = (Get-NoteVersion $s.target); now = $(if ($s.from) { Get-NoteVersion $s.from } else { '' }) }
        })
        Save-AddedFolders $backup $addon $steps
        foreach ($s in $steps | Where-Object { $_.had }) {
            Move-Folder $s.target $s.saved
            $s.moved = $true
        }
        foreach ($s in $steps | Where-Object { $_.from }) {
            Move-Folder $s.from $s.target
            $s.placed = $true
        }
    } catch {
        $why = $_.Exception.Message
        # New folders go back to the unpacked copy, which saves downloading it again.
        foreach ($s in $steps | Where-Object { $_.placed }) { try { Move-Folder $s.target $s.from; $s.placed = $false } catch { } }
        foreach ($s in $steps | Where-Object { $_.moved -and -not $_.placed }) { try { Move-Folder $s.saved $s.target; $s.moved = $false } catch { } }
        Repair-Leftovers $config.addonsPath
        $stuck = @($steps | Where-Object { $_.placed -or ($_.had -and -not (Test-Path -LiteralPath $_.target)) })
        Close-Note $note (-not $stuck); Remove-EmptyBackup $backup
        if (-not $stuck) { throw "$why $(if ($steps | Where-Object { $_.had }) { 'Your old version is still installed.' } else { 'Nothing was installed.' })" }
        $why += " These folders couldn't be put back: $($stuck.name -join ', ')."
        if ($stuck | Where-Object { $_.moved }) { $why += " Their old version is safe in $(Split-Path @($stuck | Where-Object { $_.moved })[0].saved -Parent). Close WoW, then click Check for updates to put it back." }
        throw $why
    }
    Clear-Version $addon.name   # the caller saves the new one; killed before that, the next check must not go by the old one
    Close-Note $note $true
    foreach ($s in $steps | Where-Object { $_.extra -and $_.moved }) { Remove-Folder $s.saved }
    Remove-EmptyBackup $backup
    $addon | Add-Member -NotePropertyName folders -NotePropertyValue $new -Force
    Save-AddonSetting $config @($addon) 'folders'
    return $new
}

# Backups that hold something, newest first. An empty one (left by a failed update) doesn't count.
function Get-Backups {
    Repair-Leftovers $BackupRoot
    foreach ($b in @(Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike $script:SidePattern } | Sort-Object Name -Descending)) {
        if (-not (Get-Notes $b.FullName)) { Repair-Leftovers $b.FullName }
        if (Get-AddonDirs $b.FullName | Where-Object { Test-HasFiles $_.FullName }) { $b }
    }
}

function Remove-OldBackups {
    # Count only backups without an empty folder in them, so a bad one never pushes out a good one.
    # One with unfinished work may hold the only copy of an addon: never deleted.
    $good = 0
    foreach ($b in @(Get-Backups | Where-Object { -not (Get-Notes $_.FullName) })) {
        if ($good -ge $KeepBackups) { Remove-Folder $b.FullName }
        elseif (-not (Get-AddonDirs $b.FullName | Where-Object { -not (Test-HasFiles $_.FullName) })) { $good++ }
    }
    Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $d = Get-FullPath $_.FullName; -not (Test-HasFiles $d @((Join-Path $d $script:FromFile), (Join-Path $d $script:AddedFile))) } | ForEach-Object { Remove-Folder $_.FullName }
}

# Copies what $to doesn't have from $from; never replaces a file. Each file gets its name only once it is whole.
function Copy-Missing([string]$from, [string]$to) {
    [void][IO.Directory]::CreateDirectory($to)
    foreach ($x in (New-Object IO.DirectoryInfo $from).GetFileSystemInfos()) {
        $dest = Join-Path $to $x.Name
        if ($x -is [IO.DirectoryInfo]) { Copy-Missing $x.FullName $dest }
        elseif (-not (Test-Path -LiteralPath $dest)) { if (Test-Path -LiteralPath "$dest.gsu-part") { Remove-Item -LiteralPath "$dest.gsu-part" -Force }; [IO.File]::Copy($x.FullName, "$dest.gsu-part"); [IO.File]::Move("$dest.gsu-part", $dest) }
    }
}

# Puts the newest backup's folders back. Returns the folder names restored (empty if no backup).
# All or nothing: if any folder can't be swapped everything goes back as it was.
# $tell: a list that gets the lines to show the player afterwards (see Get-AddedLeft).
function Restore-LastBackup($config, [Collections.ArrayList]$tell) {
    $left = Repair-Unfinished $config
    Assert-Finished $left $null $left.stuck
    $last = Get-Backups | Select-Object -First 1
    # Was the last update or undo cut off? Then putting that right was the undo; don't undo the update before it as well.
    if ($left.fixed -and -not ($last -and $left.where -contains $last.FullName)) { Set-Undone $config $left.fixed; return $left.fixed }
    if (-not $last) { return @() }
    if ($left.away -contains $last.FullName) { throw "The last update or undo was cut off in an AddOns folder that isn't there now, so nothing was changed. Its old versions are safe in $($last.FullName). To undo the update before it instead, move that folder somewhere else, such as your Desktop, and try again." }
    $from = Get-OtherFolder $last.FullName $config
    if ($from) { throw "The last update was made in another AddOns folder ($from), so nothing was changed. To undo it, switch back to that folder with Change folder and try again. The old versions are safe in $($last.FullName)." }
    $steps = @(foreach ($dir in Get-AddonDirs $last.FullName) { @{ name = $dir.Name; saved = $dir.FullName; target = (Join-Path $config.addonsPath $dir.Name) } })
    # Half a backup (versions up to 1.0.9 could leave one) must not replace a working addon.
    $bad = @($steps | Where-Object {
        -not (Test-HasFiles $_.saved) -or
        ((Get-ChildItem -LiteralPath $_.target -Filter *.toc -ErrorAction SilentlyContinue) -and -not (Get-ChildItem -LiteralPath $_.saved -Filter *.toc))
    })
    if ($bad) { throw "The last backup is missing files for $($bad.name -join ', '), so it wasn't used and nothing was changed. To undo the update before it instead, move the folder $($last.FullName) somewhere else, such as your Desktop, and try again." }
    # Versions up to 1.0.9 could split a folder: the .toc and the rest in the backup, a file that was open still in AddOns.
    # That file may be the only copy, so it joins the backup before the swap throws the folder out.
    foreach ($s in $steps) {
        if ((Test-Path -LiteralPath $s.target) -and -not (Get-ChildItem -LiteralPath $s.target -Filter *.toc) -and (Get-ChildItem -LiteralPath $s.saved -Filter *.toc)) {
            try { Copy-Missing (Get-FullPath $s.target) $s.saved }
            catch { throw "A file in $($s.name) couldn't be read, so nothing was undone. Close WoW and anything else using it, then try again. (Windows says: $($_.Exception.GetBaseException().Message))" }
        }
    }
    $note = New-Note $last.FullName 'undo' $config $null @(foreach ($s in $steps) {
        @{ name = $s.name; saved = $s.name; had = $true; new = $true; old = (Get-NoteVersion $s.saved); now = (Get-NoteVersion $s.target) }
    })
    $done = $false
    try {
        Switch-Folders $config.addonsPath $steps
        $names = @($steps | ForEach-Object { $_.name })
        Set-Undone $config $names $null $last.FullName
        $done = $true
    } catch { $done = -not ($steps | Where-Object { $_.placed -or $_.moved }); throw }
    finally { Close-Note $note $done }
    if ($null -ne $tell) { try { foreach ($t in Get-AddedLeft $last.FullName $config $names) { [void]$tell.Add($t) } } catch { } }   # the undo itself is done
    Remove-Folder $last.FullName
    return @($left.fixed + $names | Select-Object -Unique)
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

# $null when CurseForge couldn't be checked, which says nothing about the addon.
function Test-CurseforgeHasFlavor($config, $projectId) {
    try { Get-CurseforgeLatest $config @{ projectId = $projectId } | Out-Null; return $true }
    catch { if ($_.Exception.Message -like 'no release file for*' -or $_.Exception.Message -like '*(404)*') { return $false }; return $null }
}

# Scans the AddOns folder for addons that aren't tracked yet. Matches folders against known-addons.json
# first (prefers GitHub sources), then any folder whose .toc names a CurseForge project.
# Returns candidates: @{ name; entry (to add to addons.json); folders; available; why; unchecked (its site couldn't be reached) }
function Find-NewAddons($config) {
    $known = @()
    $knownPath = Join-Path $Root 'known-addons.json'
    if (Test-Path -LiteralPath $knownPath) { $known = Get-Content -LiteralPath $knownPath -Raw | ConvertFrom-Json; $known = @($known) }   # two steps: PS 5.1 pipes a JSON array as one item

    $trackedNames = @($config.addons | ForEach-Object { $_.name })
    $trackedIds   = @($config.addons | ForEach-Object { $_.projectId; $_.curseId } | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $trackedWowi  = @($config.addons | ForEach-Object { $_.wowiId } | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $trackedDirs  = @($config.addons | ForEach-Object { $_.folder; $_.folders } | Where-Object { $_ })
    $wowi = Get-WowiForeverMap $config
    $noWowi = $null -eq $wowi; if ($noWowi) { $wowi = @{} }

    $found = [ordered]@{}
    if (-not $config.addonsPath) { return @() }   # no AddOns folder picked yet (a bare Get-ChildItem would list the current folder instead)
    foreach ($dir in Get-AddonDirs $config.addonsPath) {
        if ($trackedDirs -contains $dir.Name) { continue }
        $cid = Get-TocField $dir.FullName 'X-Curse-Project-ID'
        if ($cid -notmatch '^[0-9]{1,9}$') { $cid = $null }   # left as "XXXXX" or "@project-id@" by its author: one such addon must not stop the whole search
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
            $has = Test-CurseforgeHasFlavor $config $c.entry.projectId
            $c.available = [bool]$has; $c.unchecked = $null -eq $has
            # No Forever file on CurseForge? WoWInterface may have one.
            $w = $wowi[$main]
            if (-not $c.available -and $w -and $trackedWowi -notcontains [string]$w.id) {
                $c.name = $w.title; $c.entry = New-WowiEntry $w; $c.available = $true; $c.unchecked = $false; $c.why = 'WoWInterface'
            }
        }
        $c.entry = [pscustomobject]@{} | Add-Member -PassThru -NotePropertyMembers (@{ name = $c.name; hold = $false } + (ConvertTo-Hash $c.entry))
    }
    return @($found.Values) + @(if ($noWowi) { @{ name = 'WoWInterface addons'; available = $false; unchecked = $true } })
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
    catch [Net.WebException] {
        if ($_.Exception.Message -like '*(404)*') { throw "$repo has no published releases to download." }
        throw "GitHub couldn't be checked for $repo. ($($_.Exception.GetBaseException().Message))"
    }
    if ($latest.file -match "-$($config.flavor)\.zip$") { $entry | Add-Member -NotePropertyName assetPattern -NotePropertyValue "-$($config.flavor)\.zip$" }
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
        foreach ($dir in Get-AddonDirs $config.addonsPath | Sort-Object { $_.Name.Length }) {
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
    catch {
        if ($_.Exception.Message -like 'no release file for*') { throw "$name has no WoW $($config.flavor) release on CurseForge." }
        if ($_.Exception.Message -like '*(404)*') { throw "CurseForge has no addon with Project ID $id. Check the number." }
        throw "CurseForge couldn't be checked for $name. ($($_.Exception.GetBaseException().Message))"
    }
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
$script:StartupDir  = [Environment]::GetFolderPath('Startup')   # empty when that folder is missing: then its usual place
if (-not $StartupDir) { $script:StartupDir = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup" }
$script:StartupLink = Join-Path $StartupDir 'Grumpy Shark addon check.lnk'
function Test-StartupCheck { Test-Path -LiteralPath $StartupLink }
function Set-StartupCheck([bool]$on) {
    if (-not $on) { Remove-Item -LiteralPath $StartupLink -ErrorAction SilentlyContinue; return }
    [void][IO.Directory]::CreateDirectory($StartupDir)
    $s = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLink)
    $s.TargetPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $s.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $Root 'Update-Addons.ps1')`" -Notify"
    $s.WorkingDirectory = $Root
    $s.IconLocation = "$(Join-Path $Root 'art\grumpy-shark.ico'),0"
    $s.WindowStyle = 7
    $s.Save()
}

# ---------- one window at a time ----------
# Two windows each keep the list in memory, and the last one to save wins: an addon added in the other is gone. So each install
# folder has one window. Windows lets go of the lock by itself when the window's process ends, a crash included.
# Returns the lock, or nothing when another window has it after $waitMs.
function Enter-OneWindow([int]$waitMs = 0) {
    $id = (Get-FullPath $Root).ToLowerInvariant() -replace '[\\/:]', '_'
    if ($id.Length -gt 180) { $id = $id.Substring($id.Length - 180) }   # a lock's name can be 260 long at most
    try { $m = New-Object Threading.Mutex $false, "Local\GrumpySharkUpdater-$id" }
    catch [UnauthorizedAccessException] { return }              # a window run as administrator has it
    catch { return (New-Object Threading.Mutex $true) }         # no lock to be had: better two windows than none
    try { $got = $m.WaitOne($waitMs) } catch [Threading.AbandonedMutexException] { $got = $true }   # the last window crashed: it's ours now
    if ($got) { return $m }
    $m.Dispose()
}

function Exit-OneWindow($lock) {
    if (-not $lock) { return }
    try { $lock.ReleaseMutex() } catch { }   # let go of already
    $lock.Dispose()
}

# Backups sort by name, so a new one must come after all others: with the clock set back it would be tidied away as the oldest,
# and Undo would pick another. Always the same calendar, whatever Windows is set to (Thai years are 543 ahead).
function New-BackupPath {
    $f = 'yyyy-MM-dd_HHmmss'; $any = [Globalization.CultureInfo]::InvariantCulture
    $name = [datetime]::Now.ToString($f, $any)
    $last = Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{4}-\d\d-\d\d_\d{6}$' } | Sort-Object Name | Select-Object -Last 1
    $at = [datetime]::MinValue
    if ($last -and $last.Name -ge $name -and [datetime]::TryParseExact($last.Name, $f, $any, 'None', [ref]$at)) { $name = $at.AddSeconds(1).ToString($f, $any) }
    Join-Path $BackupRoot $name
}
