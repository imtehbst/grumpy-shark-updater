# Self-check for signed self-updates: tools\Sign-Release.ps1 makes a key and signs a release, and the updater
# installs only a correctly signed release - an unsigned, tampered, wrongly signed or relabelled one is refused
# with nothing changed. Also checks that with no key (signing not switched on) it updates as 1.0.9 did.
# Offline: makes its own test key and fake releases in a throwaway folder. Never touches your real key.
# Run: powershell -ExecutionPolicy Bypass -File tests\Test-Signature.ps1
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot -Parent
$tmp = if ($env:TEMP) { $env:TEMP } else { [IO.Path]::GetTempPath() }
$box = Join-Path $tmp ('gsu-sig-' + [guid]::NewGuid().ToString('N'))
function Assert($ok, $msg) { if (-not $ok) { throw "FAIL: $msg" }; "ok   $msg" }
function P { Join-Path $box ($args -join [IO.Path]::DirectorySeparatorChar) }   # P a b c = <box>/a/b/c
$ps = (Get-Process -Id $PID).Path   # the same PowerShell that runs this test
function Sign { $ErrorActionPreference = 'Continue'; & $ps -NoProfile -ExecutionPolicy Bypass -File (P repo tools Sign-Release.ps1) @args *>&1 | Out-String }
function FileUrl($path) { (New-Object Uri ((Resolve-Path -LiteralPath $path).Path)).AbsoluteUri }
function Get-Snapshot($dir) {
    Get-ChildItem $dir -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.FullName.Substring($dir.Length))=$((Get-FileHash $_.FullName -Algorithm SHA256).Hash)" } | Out-String
}
Add-Type -AssemblyName System.IO.Compression.FileSystem

try {
    # a copy of the repo where the release key gets made (the key itself goes in a folder outside it)
    New-Item -ItemType Directory (P repo tools), (P keys) | Out-Null
    Copy-Item (Join-Path $src 'UpdaterCore.ps1'), (Join-Path $src 'VERSION') (P repo)
    Copy-Item ([IO.Path]::Combine($src, 'tools', 'Sign-Release.ps1')) (P repo tools)
    [IO.File]::WriteAllText((P repo UpdaterCore.ps1), ([IO.File]::ReadAllText((P repo UpdaterCore.ps1)) -replace "(?m)^\`$script:AppSigningKey = '[^']*'", "`$script:AppSigningKey = ''"))
    $key = P keys test.private.xml

    $out = Sign -NewKey -KeyPath (P repo tools in-repo.private.xml)
    Assert (-not (Test-Path (P repo tools in-repo.private.xml))) 'refuses to keep the private key inside the updater folder'
    $out = Sign -NewKey -KeyPath $key
    Assert ((Test-Path $key) -and ([IO.File]::ReadAllText($key) -match '<D>')) "-NewKey saves the private key outside the folder`n$out"
    $core = [IO.File]::ReadAllText((P repo UpdaterCore.ps1))
    Assert ($core -match "(?m)^\`$script:AppSigningKey = '<RSAKeyValue><Modulus>[^']+</Exponent></RSAKeyValue>'\r?$") '-NewKey writes the public key into UpdaterCore.ps1'
    Assert ($core -notmatch '<D>') 'only the public half goes into UpdaterCore.ps1'
    $before = $core
    $out = Sign -NewKey -KeyPath $key
    Assert (([IO.File]::ReadAllText((P repo UpdaterCore.ps1)) -eq $before) -and $out -match 'already') 'a second -NewKey refuses and changes nothing'

    # fake releases: zips shaped like GitHub's (one top folder) holding the keyed UpdaterCore.ps1
    function New-Release($version, $name = "grumpy-shark-updater-$version.zip", $extra = 'new program file') {
        $stage = P ('stage-' + [guid]::NewGuid().ToString('N')); $top = Join-Path $stage "grumpy-shark-updater-$version"
        New-Item -ItemType Directory (Join-Path $top 'art') | Out-Null
        Copy-Item (P repo UpdaterCore.ps1) $top
        $version | Set-Content (Join-Path $top 'VERSION')
        $extra | Set-Content (Join-Path $top 'NewThing.txt')
        'icon' | Set-Content ([IO.Path]::Combine($top, 'art', 'grumpy-shark.ico'))
        New-Item -ItemType Directory -Force (P rel) | Out-Null
        $zip = P rel $name
        [IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip)
        Remove-Item $stage -Recurse -Force
        return $zip
    }
    $good = New-Release '9.9.9'
    $out = Sign -Zip $good -KeyPath $key
    Assert ((Test-Path "$good.sig") -and $out -match 'Signed version 9\.9\.9') "Sign-Release signs a release zip`n$out"

    # a friend's install: program files plus their own list, state, backups and art
    $inst = P inst
    New-Item -ItemType Directory (Join-Path $inst 'art'), ([IO.Path]::Combine($inst, 'backups', '2026-01-01_000000', 'SomeAddon')) | Out-Null
    Copy-Item (P repo UpdaterCore.ps1) $inst
    '1.0.10' | Set-Content (Join-Path $inst 'VERSION')
    '{"addonsPath":"X:\\AddOns","addons":[{"name":"Mine"}]}' | Set-Content (Join-Path $inst 'addons.json')
    '{"Mine":"1"}' | Set-Content (Join-Path $inst 'state.json')
    'my art' | Set-Content ([IO.Path]::Combine($inst, 'art', 'personal.png'))

    . (Join-Path $inst 'UpdaterCore.ps1')
    Assert ($AppSigningKey -match '<Modulus>') 'the installed updater has signing switched on'
    function Try-Install($u) { try { Install-AppUpdate $u $inst; 'installed' } catch [Security.SecurityException] { "refused: $($_.Exception.Message)" } }
    function U($zip, $sig, $version = '9.9.9') { @{ version = $version; url = 'https://example.invalid/'; zip = $(if ($zip) { FileUrl $zip }); sig = $(if ($sig) { FileUrl $sig }) } }
    $snap = Get-Snapshot $inst

    # Get-AppUpdate picks the uploaded zip + .sig, never GitHub's unsigned source zip
    function Get-Json($url) { [pscustomobject]@{ tag_name = 'v9.9.9'; html_url = 'https://example.invalid/rel'; zipball_url = 'https://example.invalid/zipball'
        assets = @([pscustomobject]@{ name = 'grumpy-shark-updater-9.9.9.zip'; browser_download_url = 'https://example.invalid/a.zip' },
                   [pscustomobject]@{ name = 'grumpy-shark-updater-9.9.9.zip.sig'; browser_download_url = 'https://example.invalid/a.zip.sig' }) } }
    $u = Get-AppUpdate
    Assert ($u.version -eq '9.9.9' -and $u.zip -eq 'https://example.invalid/a.zip' -and $u.sig -eq 'https://example.invalid/a.zip.sig') 'Get-AppUpdate uses the signed release files'
    function Get-Json($url) { [pscustomobject]@{ tag_name = 'v9.9.9'; html_url = 'x'; zipball_url = 'https://example.invalid/zipball'; assets = @() } }
    $u = Get-AppUpdate
    Assert ($u -and -not $u.zip -and -not $u.sig) 'a release with no signed files offers no download'

    Assert ((Try-Install (U $null $null)) -like 'refused: *isn''t signed*') 'an unsigned release (no .sig) is refused'
    Assert ((Try-Install (U $good $null)) -like 'refused: *isn''t signed*') 'a zip without its signature is refused'

    $tampered = P rel tampered.zip; Copy-Item $good $tampered
    $f = [IO.File]::Open($tampered, 'Append'); $f.WriteByte(0); $f.Dispose()
    Assert ((Try-Install (U $tampered "$good.sig")) -like 'refused: *match imtehbst''s signature*') 'a zip changed after signing is refused'

    Assert ((Try-Install (U $good "$good.sig" '9.9.10')) -like 'refused: *match imtehbst''s signature*') 'a signed release passed off as another version is refused'

    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider 3072
    $wrong = P rel wrong.sig
    [IO.File]::WriteAllText($wrong, [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes((Get-ReleaseStatement '9.9.9' $good)), 'SHA256'))); $rsa.Dispose()
    Assert ((Try-Install (U $good $wrong)) -like 'refused: *match imtehbst''s signature*') 'a release signed with someone else''s key is refused'
    'not base64 !!' | Set-Content (P rel junk.sig)
    Assert ((Try-Install (U $good (P rel junk.sig))) -like 'refused: *match imtehbst''s signature*') 'a garbage signature is refused'

    $mislabelled = New-Release '9.9.8' 'grumpy-shark-updater-9.9.9.zip.tmp'   # VERSION inside says 9.9.8
    $relabel = P rel relabel.sig
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider; $rsa.FromXmlString([IO.File]::ReadAllText($key))
    [IO.File]::WriteAllText($relabel, [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes((Get-ReleaseStatement '9.9.9' $mislabelled)), 'SHA256'))); $rsa.Dispose()
    Assert ((Try-Install (U $mislabelled $relabel)) -like 'refused: *says it''s version ''9.9.8''*') 'a signed zip whose VERSION file disagrees is refused'

    Assert ((Get-Snapshot $inst) -eq $snap) 'after every refusal the install is exactly as it was'
    try { Install-AppUpdate (U $null $null) $inst } catch { $msg = $_.Exception.Message }
    Assert ($msg -match 'NOT installed' -and $msg -match 'Nothing was changed') "refusal message is friendly: $msg"

    Assert ((Try-Install (U $good "$good.sig")) -eq 'installed') 'a correctly signed release installs'
    Assert ((Get-Content (Join-Path $inst 'VERSION') | Select-Object -First 1) -eq '9.9.9') 'VERSION now says 9.9.9'
    Assert (Test-Path (Join-Path $inst 'NewThing.txt')) 'new program files arrived'
    Assert ((Get-Content (Join-Path $inst 'addons.json') -Raw) -match 'Mine') 'addons.json untouched'
    Assert ((Test-Path (Join-Path $inst 'state.json')) -and (Test-Path ([IO.Path]::Combine($inst, 'art', 'personal.png'))) -and (Test-Path ([IO.Path]::Combine($inst, 'backups', '2026-01-01_000000', 'SomeAddon')))) 'state, own art and backups untouched'

    # signing not switched on (empty key, like this code before Sign-Release.ps1 -NewKey): updates as 1.0.9 did
    $script:AppSigningKey = ''
    function Get-Json($url) { [pscustomobject]@{ tag_name = 'v9.9.10'; html_url = 'x'; zipball_url = 'https://example.invalid/zipball'; assets = @() } }
    $script:AppVersion = '9.9.9'
    $u = Get-AppUpdate
    Assert ($u.zip -eq 'https://example.invalid/zipball') 'with no key, Get-AppUpdate uses GitHub''s source zip as before'
    $legacy = New-Release '9.9.10' 'legacy.zip' 'legacy'
    Assert ((Try-Install (U $legacy $null '9.9.10')) -eq 'installed') 'with no key, an unsigned release still installs as before'
    'ALL OK'
} finally {
    Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue
}
