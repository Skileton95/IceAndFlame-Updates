param(
    [Parameter(Mandatory)][string]$Repo,
    [string]$Branch = "main",
    [Parameter(Mandatory)][string]$Message,
    [Parameter(Mandatory)][hashtable]$Files,
    [Parameter(Mandatory)][string]$ExpectedHead,
    [Parameter(Mandatory)][hashtable]$ExpectedHashes,
    [Parameter(Mandatory)][hashtable]$CandidateHashes,
    [Parameter(Mandatory)][string]$PublicKeyPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$check = Join-Path $PSScriptRoot "Assert-ManifestFiles.ps1"
$names = @('manifest-beta.json','manifest-beta.json.sig')
if ($Repo -cne 'Skileton95/IceAndFlame-Updates' -or $Branch -cne 'main' -or
    $ExpectedHead -cnotmatch '\A[0-9a-f]{40}\z' -or $Files.Count -ne 2 -or
    $ExpectedHashes.Count -ne 2 -or $CandidateHashes.Count -ne 2) { throw 'Expected a signed Beta pair and pinned head.' }
foreach ($name in $names) {
    if ($name -cnotin $Files.Keys -or [string]$ExpectedHashes[$name] -cnotmatch '\A[0-9a-f]{40}\z' -or
        [string]$CandidateHashes[$name] -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Unexpected Beta publication paths or hashes.' }
}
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
if ($ref.object.sha -cne $ExpectedHead) { throw 'Updates branch advanced.' }
foreach ($path in $names) {
    $actual = Get-Api "repos/$Repo/contents/${path}?ref=$($ref.object.sha)"
    if ([string]$actual.sha -ne [string]$ExpectedHashes[$path]) { throw "Remote $path changed while preparing publication." }
}
$request = [IO.Path]::GetTempFileName()
$downloaded = @{}
try {
    $entries = @(
        foreach ($path in $names) {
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
            if ((Get-FileHash -LiteralPath $downloaded[$path] -Algorithm SHA256).Hash.ToLowerInvariant() -cne $CandidateHashes[$path]) {
                throw 'Candidate changed after preflight.'
            }
            @{ path=$path; contents=$content }
        }
    )
    & $check -Files $downloaded -PublicKeyPath $PublicKeyPath
    # Compare and swap the reviewed head, including against a concurrent rewind.
    $change = @{
        branch = @{ repositoryNameWithOwner=$Repo; branchName=$Branch }
        expectedHeadOid=$ExpectedHead
        message=@{ headline=$Message }
        fileChanges=@{ additions=$entries }
    }
    $result = Post-Api 'graphql' @{
        query='mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }'
        variables=@{ input=$change }
    }
    if ($result.PSObject.Properties['errors']) { throw 'Atomic Beta commit rejected.' }
    $oid = $result.data.createCommitOnBranch.commit.oid
    if ($oid -cnotmatch '\A[0-9a-f]{40}\z' -or
        (Get-Api "repos/$Repo/git/ref/heads/$Branch").object.sha -cne $oid) { throw 'Unexpected commit or concurrent update.' }
    foreach ($entry in $entries) {
        $actual = Get-Api "repos/$Repo/contents/$($entry.path)?ref=$oid"
        if ($actual.path -cne $entry.path -or $actual.type -cne 'file' -or $actual.encoding -cne 'base64' -or
            [Convert]::ToBase64String([Convert]::FromBase64String($actual.content)) -cne $entry.contents) {
            throw 'Unexpected published Beta pair.'
        }
    }
    Write-Host "Published the Beta pair atomically in commit $oid."
}
finally {
    [IO.File]::Delete($request)
    foreach ($path in $downloaded.Values) { [IO.File]::Delete($path) }
}
