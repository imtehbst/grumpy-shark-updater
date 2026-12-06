# Self-check: a GitHub addon whose newest release has no zip yet falls back to the release before it,
# and a damaged addons.json gives a clear message (and a .bak to restore from). Offline, throwaway folder.
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-Fallback.ps1
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot -Parent
$box = Join-Path $env:TEMP ('gsu-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory "$box\app" | Out-Null
Copy-Item "$src\UpdaterCore.ps1" "$box\app"
function Assert($ok, $msg) { if (-not $ok) { throw "FAIL: $msg" }; "ok   $msg" }

try {
    . "$box\app\UpdaterCore.ps1"
    $cfg = [pscustomobject]@{ addonsPath = ''; flavor = 'forever'; curseforgeGameVersionTypeId = 88568; addons = @() }
    $addon = [pscustomobject]@{ repo = 'x/y'; assetPattern = '-forever\.zip$' }
    function zip($n) { [pscustomobject]@{ name = $n; browser_download_url = "https://example.invalid/$n" } }

    # newest release still uploading (no files), a pre-release with a zip (must be skipped), then a good one
    function Get-Json($url) {
        ,@([pscustomobject]@{ tag_name = 'v3'; draft = $false; prerelease = $false; assets = @() },
           [pscustomobject]@{ tag_name = 'v3-beta'; draft = $false; prerelease = $true; assets = @(zip 'A-v3b-forever.zip') },
           [pscustomobject]@{ tag_name = 'v2'; draft = $false; prerelease = $false; assets = @(zip 'A-v2-forever.zip') })
    }
    $l = Get-GithubLatest $cfg $addon
    Assert ($l.version -eq 'v2' -and $l.file -eq 'A-v2-forever.zip') "empty newest release falls back to v2 (got $($l.version))"

    function Get-Json($url) { ,@([pscustomobject]@{ tag_name = 'v3'; draft = $false; prerelease = $false; assets = @() }) }
    $msg = try { Get-GithubLatest $cfg $addon; '' } catch { $_.Exception.Message }
    Assert ($msg -match 'no forever zip in release v3') "only an empty release gives the old clear error ($msg)"

    # damaged addons.json: clear message, and Save-Config left a .bak to restore from
    Save-Config $cfg; Save-Config $cfg
    Assert (Test-Path "$ConfigPath.bak") 'saving keeps a copy in addons.json.bak'
    '{ "addons": [ {' | Set-Content $ConfigPath
    $msg = try { Read-Config | Out-Null; '' } catch { $_.Exception.Message }
    Assert ($msg -match 'addons.json is damaged' -and $msg -match 'addons.json.bak') "damaged addons.json says so and points to the .bak"
    'ALL OK'
} finally {
    Remove-Item -Recurse -Force $box -ErrorAction SilentlyContinue
}
