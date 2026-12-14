param(
    [Parameter(Mandatory)][string]$Repo,
    [string]$Branch = "main",
    [Parameter(Mandatory)][string]$Message,
    [Parameter(Mandatory)][hashtable]$Files,
    [hashtable]$ExpectedHashes = @{},
    [string]$PublicKeyPath = ""
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$check = Join-Path $PSScriptRoot "Assert-ManifestFiles.ps1"
& $check -Files $Files -PublicKeyPath $PublicKeyPath

function Get-Api([string]$Endpoint) {
    $json = gh api $Endpoint
    if ($LASTEXITCODE -ne 0) { throw "Cannot read $Endpoint" }
    return ($json | ConvertFrom-Json)
}
function Post-Api([string]$Endpoint, [object]$Payload, [string]$Method = "POST") {
    [IO.File]::WriteAllText($request, ($Payload | ConvertTo-Json -Depth 10 -Compress), $utf8)
    $result = gh api --method $Method $Endpoint --input $request
    if ($LASTEXITCODE -ne 0) { throw "Cannot update $Endpoint" }
    return ($result | ConvertFrom-Json)
}
function Get-BlobId([byte[]]$Bytes) {
    # Git object identity only. Trust comes from the independent RSA check.
    $header = [Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)" + [char]0)
    $hash = [Security.Cryptography.SHA1]::Create()
    try { return [BitConverter]::ToString($hash.ComputeHash([byte[]]($header + $Bytes))).Replace('-','').ToLowerInvariant() }
    finally { $hash.Dispose() }
}

$ref = Get-Api "repos/$Repo/git/ref/heads/$Branch"
foreach ($path in $ExpectedHashes.Keys) {
    $actual = Get-Api "repos/$Repo/contents/${path}?ref=$($ref.object.sha)"
    if ([string]$actual.sha -ne [string]$ExpectedHashes[$path]) { throw "Remote $path changed while preparing publication." }
}
$parent = Get-Api "repos/$Repo/git/commits/$($ref.object.sha)"
$request = [IO.Path]::GetTempFileName()
$downloaded = @{}
try {
    $entries = @(
        foreach ($path in $Files.Keys) {
            $bytes = [IO.File]::ReadAllBytes($Files[$path])
            $content = [Convert]::ToBase64String($bytes)
            $oid = Get-BlobId $bytes
            $posted = Post-Api "repos/$Repo/git/blobs" @{ encoding="base64"; content=$content }
            if ($posted.sha -cne $oid) { throw "Unexpected blob ID for $path." }
            $blob = Get-Api "repos/$Repo/git/blobs/$oid"
            $remote = [Convert]::FromBase64String($blob.content)
            if ($blob.sha -cne $oid -or $blob.encoding -cne 'base64' -or
                [Convert]::ToBase64String($remote) -cne $content) { throw "Blob readback mismatch for $path." }
            $downloaded[$path] = [IO.Path]::GetTempFileName()
            [IO.File]::WriteAllBytes($downloaded[$path], $remote)
            @{ path=$path; mode="100644"; type="blob"; sha=$oid }
        }
    )
    & $check -Files $downloaded -PublicKeyPath $PublicKeyPath
    $tree = Post-Api "repos/$Repo/git/trees" @{ base_tree=$parent.tree.sha; tree=$entries }
    $commit = Post-Api "repos/$Repo/git/commits" @{ message=$Message; tree=$tree.sha; parents=@($ref.object.sha) }
    [void](Post-Api "repos/$Repo/git/refs/heads/$Branch" @{ sha=$commit.sha; force=$false } "PATCH")
    Write-Host "Published $($Files.Count) files atomically in commit $($commit.sha)."
}
finally {
    [IO.File]::Delete($request)
    foreach ($path in $downloaded.Values) { [IO.File]::Delete($path) }
}
