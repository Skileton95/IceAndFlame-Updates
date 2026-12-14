#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/ManifestPublicationPolicy.ps1"
$project = Join-Path $PSScriptRoot 'ManifestSigner/ManifestSigner.csproj'
$manifest = (Resolve-Path "$PSScriptRoot/../manifest-beta.json").Path
$bytes = [IO.File]::ReadAllBytes($manifest)
$signer = [Security.Cryptography.RSA]::Create(2048)
$verifier = [Security.Cryptography.RSA]::Create()
$privateFile = [IO.Path]::GetTempFileName()
$signatureFile = [IO.Path]::GetTempFileName()
try {
    $private = $signer.ExportPkcs8PrivateKeyPem()
    $public = $signer.ExportSubjectPublicKeyInfoPem()
    $pair = Get-ValidatedManifestSigningKey -PublicKeyPem $public -PrivateKeyPem $private -SignerProject $project
    if (!$pair.Enabled -or $pair.PublicKeyPem -cne $public) { throw 'Unexpected public key.' }
    $verifier.ImportFromPem($pair.PublicKeyPem)
    [IO.File]::WriteAllText($privateFile, $private, [Text.UTF8Encoding]::new($false))
    $private = $null
    dotnet run --no-build --project $project -c Release -- sign $privateFile $manifest $signatureFile
    if ($LASTEXITCODE -ne 0) { throw 'Signing failed.' }
    $signature = [Convert]::FromBase64String([IO.File]::ReadAllText($signatureFile))
    $hash = [Security.Cryptography.HashAlgorithmName]::SHA256
    $padding = [Security.Cryptography.RSASignaturePadding]::Pkcs1
    if (!$verifier.VerifyData($bytes, $signature, $hash, $padding)) { throw 'Invalid signature.' }
    $bytes[0] = $bytes[0] -bxor 1
    if ($verifier.VerifyData($bytes, $signature, $hash, $padding)) { throw 'Modified bytes accepted.' }
    'PASS Beta signature (RSA SHA-256 PKCS#1), modified bytes rejected.'
} finally {
    $private = $null
    $verifier.Dispose()
    $signer.Dispose()
    [IO.File]::Delete($privateFile)
    [IO.File]::Delete($signatureFile)
}
