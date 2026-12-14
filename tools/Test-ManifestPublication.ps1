#requires -Version 7.4
param([string]$Signer = (Join-Path $PSScriptRoot 'ManifestSigner/bin/Release/net10.0/ManifestSigner.dll'))
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Signer = (Resolve-Path -LiteralPath $Signer).Path
$contract = [IO.File]::ReadAllText("$PSScriptRoot/ManifestSigner/ManifestContract.cs").Replace([string][char]13, '')
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($contract)))
if ($hash -cne '041540BC6D4CDD7158D738D5D29833BEE93A84FC126434EC9183E5076F662FB5') { throw 'Unexpected shared validation contract revision.' }
$root = Join-Path ([IO.Path]::GetTempPath()) ('manifest-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $root
$rsa = [Security.Cryptography.RSA]::Create(2048)
try {
    $base = [IO.File]::ReadAllText("$PSScriptRoot/../manifest-beta.json", $utf8) | ConvertFrom-Json
    $base.patcher.releaseNotes = 'Ж "тест"'
    $base.translation.releaseNotes = "строка 1`r`nстрока 2`n"
    $base.patcher.urls = $null
    $base.patcher.blockedVersions = $null
    $base.translation.files[0].urls = @('https://mirror.invalid/first')
    $base.security = @{ signatureRequired=$false; signatureUrl=''; publicKeyId='' }
    $json = $base | ConvertTo-Json -Depth 20 -Compress
    $sample = "$root/sample.json"
    function Check-Input([byte[]]$Bytes, [bool]$Valid, [string]$Label) {
        [IO.File]::WriteAllBytes($sample,$Bytes)
        $null = & dotnet $Signer validate-manifest beta $sample 2>&1
        if (($LASTEXITCODE -eq 0) -ne $Valid) { throw "Unexpected validation result: $Label" }
    }
    Check-Input $utf8.GetBytes($json) $true 'legacy null arrays'
    $cases = [ordered]@{
        schema = { $m.schemaVersion = 4 }
        channel = { $m.channel = 'other' }
        empty = { $m.channel = '' }
        swapped = { $m.channel = 'stable' }
        missing = { $m.PSObject.Properties.Remove('patcher') }
        version = { $m.translation.version = '99999999999.0.0' }
        unicode = { $m.translation.version = '٣.0.0' }
        hash = { $m.patcher.sha256 = 'a' }
        nonhex = { $m.translation.files[0].sha256 = 'z'*64 }
        mirror = { $m.translation.files[0].urls = @('http://mirror.invalid/a') }
        caseMirror = {
            $m.patcher.PSObject.Properties.Remove('urls')
            $m.patcher | Add-Member -NotePropertyName 'Urls' -NotePropertyValue @('http://mirror.invalid/a')
        }
        userInfo = { $m.patcher.urls = @('https://user@mirror.invalid/a') }
        support = { $m.support.statusUrl = 'file:///path' }
        role = { $m.patcher.url = $m.translation.files[0].url }
        rollout = { $m.patcher.rolloutPercent = 101 }
        type = { $m.patcher.mandatory = 'true' }
        blocked = { $m.patcher.blockedVersions = @('bad') }
        nullList = { $m.translation.files = $null }
        incomplete = { $m.translation.files = @($m.translation.files[0]) }
        duplicate = { $m.translation.files[1] = $m.translation.files[0] }
        foreign = { $m.translation.files[0].name = 'other.pak' }
        security = { $m.security.signatureRequired = $true }
    }
    foreach ($case in $cases.Keys) {
        $m = $json | ConvertFrom-Json
        & $cases[$case]
        Check-Input $utf8.GetBytes(($m | ConvertTo-Json -Depth 20 -Compress)) $false $case
    }
    Check-Input $utf8.GetBytes($json.Insert(1, '"CHANNEL":"beta",')) $false 'duplicate property'
    Check-Input ([byte[]](0xef,0xbb,0xbf) + $utf8.GetBytes($json)) $false 'BOM'
    Check-Input ($utf8.GetBytes($json) + [byte]0xff) $false 'invalid UTF-8'
    Write-Host "PASS manifest contract, $($cases.Count + 3) invalid documents rejected."
    [IO.File]::WriteAllText("$root/base.json", $json, $utf8)
    $public = $rsa.ExportSubjectPublicKeyInfoPem()
    [IO.File]::WriteAllText("$root/key.pem", $public, $utf8)
    $id = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($public))).ToLowerInvariant()
    $base.security.publicKeyId = 'rsa-sha256-' + $id
    $base.security.signatureUrl = 'https://raw.githubusercontent.com/Skileton95/IceAndFlame-Updates/main/manifest-beta.json.sig'
    foreach ($style in 'LF','CRLF') {
        $base.security.signatureRequired = $style -eq 'CRLF'
        $ending = if ($style -eq 'LF') { "`n" } else { "`r`n" }
        $body = (($base | ConvertTo-Json -Depth 20) -replace '\r?\n', $ending) + $ending
        $data = $utf8.GetBytes($body)
        $proof = $rsa.SignData($data, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        [IO.File]::WriteAllBytes("$root/$style.json", $data)
        [IO.File]::WriteAllText("$root/$style.sig", [Convert]::ToBase64String($proof), $utf8)
    }
    $previous = $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM
    try {
        $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $rsa.ExportPkcs8PrivateKeyPem()
        foreach ($shell in 'pwsh','powershell.exe') {
            & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$PSScriptRoot/Test-ManifestTransport.ps1" -Root $root -Signer $Signer
            if ($LASTEXITCODE -ne 0) { throw "$shell transport checks failed." }
        }
    } finally { $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $previous }
} finally {
    $rsa.Dispose()
    Remove-Item -LiteralPath $root -Force -Recurse
}
