#requires -Version 5.1
# Child process only. No GitHub executable, network requests or signing secrets.
param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Signer)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$runtime = (Get-Command dotnet -CommandType Application | Select-Object -First 1).Source
$env:PATH = ''
$testAssembly = $Signer
$env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $null
$env:MANIFEST_SIGNING_PUBLIC_KEY_PEM = $null
$env:MANIFEST_SIGNATURE_REQUIRED = $null
$env:GH_TOKEN = $null
$env:GITHUB_TOKEN = $null
$encoding = [Text.UTF8Encoding]::new($false,$true)
$state = @{ mode=''; writes=0; patches=0; blobs=@{}; trees=0; releases=0 }
function dotnet {
    if ($args[0] -eq 'build') { $global:LASTEXITCODE = 0; return }
    if ($args[1] -notin 'validate-manifest','check-contract') { throw 'Unexpected signer operation.' }
    $rest = $args[1..($args.Length-1)]
    & $runtime $testAssembly @rest
}
function Invoke-RestMethod { throw 'Unexpected network request.' }
function Invoke-WebRequest { throw 'Unexpected network request.' }
function gh {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'auth') { return }
    if ($args[0] -eq 'release') {
        if ($args[1] -eq 'view') { $global:LASTEXITCODE = 1; return }
        $state.releases++
        throw 'Reached mock release boundary.'
    }
    if ($args[0] -ne 'api') { throw 'Unexpected call.' }
    if ($args[1] -ne '--method') {
        switch -Regex ($args[1]) {
            '/contents/manifest-beta\.json\?' {
                $data = [IO.File]::ReadAllBytes("$Root/base.json")
                return (@{ sha='old'; content=[Convert]::ToBase64String($data) } | ConvertTo-Json -Compress)
            }
            '/git/ref/heads/' {
                if ($state.mode -eq 'swap') {
                    [IO.File]::Copy("$Root/CRLF.sig", "$Root/proof.tmp", $true)
                }
                return '{"object":{"sha":"parent"}}'
            }
            '/git/commits/parent$' { return '{"tree":{"sha":"oldtree"}}' }
            '/git/blobs/([a-f0-9]{40})$' {
                $oid = $Matches[1]
                $content = $state.blobs[$oid]
                if ($state.mode -eq 'corrupt') { $content = 'QQ==' }
                return (@{ sha=$oid; encoding='base64'; content=$content } | ConvertTo-Json -Compress)
            }
            default { throw 'Unexpected read.' }
        }
    }
    $state.writes++
    if ($args[4] -ne '--input' -or $args[5] -eq '-') { throw 'Expected a request file.' }
    $payload = $encoding.GetString([IO.File]::ReadAllBytes($args[5])) | ConvertFrom-Json
    switch -Regex ($args[3]) {
        '/git/blobs$' {
            if ($payload.encoding -cne 'base64') { throw 'Blob not encoded.' }
            $data = [Convert]::FromBase64String($payload.content)
            $sha = [Security.Cryptography.SHA1]::Create()
            try { $oid = -join ($sha.ComputeHash([byte[]]($encoding.GetBytes("blob $($data.Length)" + [char]0) + $data)) | ForEach-Object { $_.ToString('x2') }) }
            finally { $sha.Dispose() }
            $state.blobs[$oid] = $payload.content
            if ($state.mode -eq 'oid') { $oid = '0'*40 }
            return (@{sha=$oid} | ConvertTo-Json -Compress)
        }
        '/git/trees$' {
            $state.trees++
            if ($payload.tree.Count -ne 2) { throw 'Incomplete tree.' }
            foreach ($entry in $payload.tree) {
                $expected = [Convert]::ToBase64String([IO.File]::ReadAllBytes($pair[$entry.path]))
                if ($expected -cne $state.blobs[$entry.sha]) { throw 'Changed bytes or wrong path.' }
            }
            return '{"sha":"tree"}'
        }
        '/git/commits$' {
            if ($payload.message -cne $note -or $payload.parents[0] -cne 'parent') { throw 'Changed commit payload.' }
            return '{"sha":"commit"}'
        }
        '/git/refs/heads/test$' {
            if ($args[2] -ne 'PATCH' -or $payload.force -ne $false -or $payload.sha -ne 'commit') { throw 'Unsafe ref update.' }
            $state.patches++
            return '{"ok":true}'
        }
        default { throw 'Unexpected write.' }
    }
}
$note = [string][char]0x0416 + ' "test"' + [char]13 + [char]10 + 'line' + [char]10
foreach ($mode in 'LF','CRLF','corrupt','oid','swap','wrong-proof','missing') {
    $style = if ($mode -eq 'CRLF') { 'CRLF' } else { 'LF' }
    $state.mode = $mode
    $state.writes = $state.patches = $state.trees = 0
    $pair = @{ 'manifest-beta.json'="$Root/$style.json"; 'manifest-beta.json.sig'="$Root/proof.tmp" }
    $proof = if ($mode -eq 'wrong-proof') { 'CRLF' } else { $style }
    [IO.File]::Copy("$Root/$proof.sig","$Root/proof.tmp",$true)
    if ($mode -eq 'missing') { $pair.Remove('manifest-beta.json.sig') }
    $failure = ''
    try {
        & "$PSScriptRoot/Commit-RemoteFiles.ps1" -Repo 'example/test' -Branch test -Message $note -Files $pair -PublicKeyPath "$Root/key.pem"
    } catch { $failure = $_.Exception.Message }
    if ($mode -in 'LF','CRLF') {
        if ($failure -or $state.patches -ne 1 -or $state.trees -ne 1) { throw "Roundtrip $mode failed. $failure" }
    } else {
        $reason = @{corrupt='readback mismatch';oid='Unexpected blob ID';swap='validation failed';'wrong-proof'='validation failed';missing='Missing detached proof'}
        if ($failure -notmatch $reason[$mode] -or $state.patches -or $state.trees) { throw "Bad failure for $mode. $failure" }
        if ($mode -eq 'swap' -and $state.writes -ne 2) { throw 'Readback proof was not tested.' }
        if ($mode -in 'missing','wrong-proof' -and $state.writes) { throw 'Bad input reached Git.' }
    }
}
# Run an isolated copy up to the mock first upload. Never use a real package.
$copy = Join-Path $Root ("test-" + [guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Path "$copy/tools","$copy/package"
Copy-Item -LiteralPath "$PSScriptRoot/../RELEASE_TRANSLATION.ps1" -Destination $copy
Copy-Item -LiteralPath "$PSScriptRoot/Assert-ManifestFiles.ps1","$PSScriptRoot/ManifestPublicationPolicy.ps1" -Destination "$copy/tools"
foreach ($item in 'RU_PATCH_1_P.pak','RU_QFONT.pak','RELEASE_NOTES.txt') {
    [IO.File]::WriteAllText("$copy/package/$item",$note,$encoding)
}
foreach ($good in $false,$true) {
    $state.releases = $state.writes = 0
    $mirror = if ($good) { 'https://test.invalid/a' } else { 'http://test.invalid/a' }
    $failure = ''
    try { & "$copy/RELEASE_TRANSLATION.ps1" -Version '100.0.1' -Channel beta -PatchMirrorUrl $mirror 1> $null 6> $null }
    catch { $failure = $_.Exception.Message }
    $reason = if ($good) { 'Reached mock release boundary' } else { 'Manifest validation failed' }
    if ($failure -notmatch $reason -or $state.writes -or $state.releases -ne [int]$good) { throw "Unexpected preflight. $failure" }
}
Write-Host "PASS PowerShell $($PSVersionTable.PSVersion) transport (7) and release preflight (2), no network."
