param(
    [Parameter(Position = 0)]
    [string]$Version,
    [ValidateSet("stable", "beta")]
    [string]$Channel = "stable",
    [string]$ReleaseNotes = "",
    [string]$MinPatcherVersion = "0.0.0",
    [string]$MinGameBuild = "",
    [string]$MaxGameBuild = "",
    [switch]$BlockUnknownGameBuild,
    [string]$PatchMirrorUrl = "",
    [string]$FontMirrorUrl = "",
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "tools/ManifestPublicationPolicy.ps1")

$Channel = $Channel.ToLowerInvariant()
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$project = Join-Path $PSScriptRoot "tools/ManifestSigner/ManifestSigner.csproj"
$signer = Join-Path $PSScriptRoot "tools/ManifestSigner/bin/Release/net10.0/ManifestSigner.dll"
$Repo = "Skileton95/IceAndFlame-Updates"
$Branch = "main"
$PackageDir = Join-Path $PSScriptRoot "package"

. (Join-Path $PSScriptRoot "tools/BetaJournal.ps1")

$RequiredFiles = @(
    @{ InstallName = "~RU_PATCH_1_P.pak"; ReleaseName = "RU_PATCH_1_P.pak" },
    @{ InstallName = "~RU_QFONT.pak"; ReleaseName = "RU_QFONT.pak" }
)

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Require-Command {
    param([string]$Name)
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command '$Name' was not found in PATH."
    }
}

function Invoke-Gh {
    param([string[]]$ArgsList)
    & gh @ArgsList
    if ($LASTEXITCODE -ne 0) {
        throw "gh command failed with exit code $LASTEXITCODE."
    }
}

function Resolve-PackageFile {
    param([string]$InstallName, [string]$ReleaseName)
    foreach ($name in @($InstallName, $ReleaseName)) {
        $candidate = Join-Path $PackageDir $name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }
    throw "Missing translation file. Put '$InstallName' or '$ReleaseName' into '$PackageDir'."
}

function Get-Sha256Lower {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Test-VersionFormat {
    param([string]$Value)
    $parsed = $null
    return $Value -cmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z' -and [version]::TryParse($Value, [ref]$parsed)
}

function New-GitObject([string]$Endpoint, [hashtable]$Payload) {
    $request = Join-Path $tempDir 'request.json'
    [IO.File]::WriteAllText($request, ($Payload | ConvertTo-Json -Compress), $utf8)
    $response = & gh api --method POST "repos/$Repo/git/$Endpoint" --input $request
    if ($LASTEXITCODE -ne 0) { throw "GitHub refused $Endpoint." }
    $response | ConvertFrom-Json
}

function Assert-CurrentHead([string]$Expected) {
    if ((Get-JournalData 'git/ref/heads/main').object.sha -cne $Expected) {
        throw 'Updates changed during preparation.'
    }
}

function Confirm-PublicPair([hashtable]$Hashes) {
    # Never retry a write when the two public paths propagate at different times.
    $path = Join-Path $tempDir 'cdn.bin'
    for ($attempt=0; $attempt -lt 12; $attempt++) {
        try {
            foreach ($name in $Hashes.Keys) {
                $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                $uri = "https://raw.githubusercontent.com/$Repo/main/${name}?ts=$ts"
                Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 15 -OutFile $path -ErrorAction Stop
                if ((Get-Sha256Lower $path) -cne $Hashes[$name]) { throw 'CDN revision pending.' }
            }
            return
        } catch {
            if ($attempt -lt 11) { Start-Sleep -Seconds 3 }
        }
    }
    throw 'Commit confirmed, CDN pair pending. Do not republish.'
}

if ($Channel -cne 'beta') { throw 'This branch accepts only explicit -Channel beta. Stable publication is disabled.' }
if ([string]::IsNullOrWhiteSpace($Version)) { $Version = (Read-Host 'New Beta translation version X.Y.Z').Trim() }
if (!(Test-VersionFormat $Version) -or !(Test-VersionFormat $MinPatcherVersion)) { throw 'Expected X.Y.Z versions.' }
$tag = "translation-beta-$Version"
$manifestName = 'manifest-beta.json'
$proofName = "$manifestName.sig"
$verify = Join-Path $PSScriptRoot 'tools/Assert-ManifestFiles.ps1'
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('WOJD-Beta-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tempDir
$privatePem = $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM
$env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $null
try {
    Require-Command 'gh'
    Require-Command 'dotnet'
    Invoke-Gh @('auth','status','--hostname','github.com')
    if (!$privatePem -or !$env:MANIFEST_SIGNING_PUBLIC_KEY_PEM) { throw 'Signed Beta publication requires the configured signing pair.' }
    & dotnet build $project -c Release --nologo
    if ($LASTEXITCODE -ne 0) { throw 'Manifest validator build failed.' }

    Write-Step "Verifying the previous signed Beta pair"
    $publicPath = Join-Path $tempDir 'public.pem'
    [IO.File]::WriteAllText($publicPath, $env:MANIFEST_SIGNING_PUBLIC_KEY_PEM, $utf8)
    $head = (Get-JournalData 'git/ref/heads/main').object.sha
    if ($head -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Invalid Updates head.' }
    $baseFiles = @{}
    $expectedHashes = @{}
    foreach ($name in $manifestName,$proofName) {
        $file = Get-JournalData "contents/${name}?ref=$head"
        if ($file.path -cne $name -or $file.encoding -cne 'base64' -or $file.type -cne 'file' -or
            $file.sha -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Invalid Beta source blob.' }
        $expectedHashes[$name] = $file.sha
        $baseFiles[$name] = Join-Path $tempDir "base-$name"
        [IO.File]::WriteAllBytes($baseFiles[$name], [Convert]::FromBase64String($file.content))
    }
    & $verify -Files $baseFiles -PublicKeyPath $publicPath
    $manifest = [IO.File]::ReadAllText($baseFiles[$manifestName], $utf8) | ConvertFrom-Json
    if ([version]$Version -le [version]$manifest.translation.version) { throw 'A newer translation version is required, even with -Force.' }
    if ($env:MANIFEST_SIGNATURE_REQUIRED -and
        (ConvertTo-ManifestRequiredSetting $env:MANIFEST_SIGNATURE_REQUIRED) -ne $manifest.security.signatureRequired) {
        throw 'Translation releases cannot change Beta signing policy.'
    }
    $state = Get-BetaPublicationState $tag
    if ($state -cne 'Unreserved') { throw "Existing Beta publication $tag ($state). Never reuse this tag." }

    Write-Step 'Preparing the complete candidate before reserving a tag'
    $notesPath = Join-Path $PackageDir 'RELEASE_NOTES.txt'
    if ([string]::IsNullOrWhiteSpace($ReleaseNotes) -and (Test-Path -LiteralPath $notesPath -PathType Leaf)) {
        $ReleaseNotes = [IO.File]::ReadAllText($notesPath, $utf8).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($ReleaseNotes)) { $ReleaseNotes = "Обновление русификатора $Version." }
    $notes = Join-Path $tempDir 'notes.txt'
    [IO.File]::WriteAllText($notes, $ReleaseNotes, $utf8)
    $translation = $manifest.translation
    $translation.version = $Version
    $translation.minPatcherVersion = $MinPatcherVersion
    $translation.releaseNotes = $ReleaseNotes
    $translation.game.minBuild = $MinGameBuild
    $translation.game.maxBuild = $MaxGameBuild
    $translation.game.blockUnknownBuild = [bool]$BlockUnknownGameBuild
    $assets = @{}
    $changed = $false
    foreach ($item in $RequiredFiles) {
        $name = $item.ReleaseName
        $source = Resolve-PackageFile $item.InstallName $name
        $copy = Join-Path $tempDir $name
        Copy-Item -LiteralPath $source -Destination $copy
        if ((Get-Item -LiteralPath $copy).Length -le 0) { throw 'Empty translation package.' }
        $assets[$name] = Get-Sha256Lower $copy
        $entry = $translation.files | Where-Object { $_.name -ceq $item.InstallName }
        if ($entry.sha256 -ne $assets[$name]) { $changed = $true }
        $entry.sha256 = $assets[$name]
        $entry.url = "https://github.com/$Repo/releases/download/$tag/$name"
        $mirror = if ($name -ceq 'RU_PATCH_1_P.pak') { $PatchMirrorUrl } else { $FontMirrorUrl }
        $urls = @()
        if (![string]::IsNullOrWhiteSpace($mirror)) { $urls = @($mirror.Trim()) }
        $entry | Add-Member -NotePropertyName urls -NotePropertyValue $urls -Force
    }
    if (!$changed -and !$Force) { throw 'Unchanged packages. -Force permits metadata changes only at a new version.' }
    $metadata = 'translation-manifest.json'
    $metadataPath = Join-Path $tempDir $metadata
    [IO.File]::WriteAllText($metadataPath, ($translation | ConvertTo-Json -Depth 40), $utf8)
    $assets[$metadata] = Get-Sha256Lower $metadataPath
    $candidate = Join-Path $tempDir $manifestName
    [IO.File]::WriteAllText($candidate, (($manifest | ConvertTo-Json -Depth 40) + [Environment]::NewLine), $utf8)
    & dotnet $signer check-contract beta $candidate
    if ($LASTEXITCODE -ne 0) { throw 'Candidate contract rejected.' }
    $proof = "$candidate.sig"
    try {
        $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $privatePem
        & dotnet $signer sign-translation $publicPath $baseFiles[$manifestName] $baseFiles[$proofName] $candidate $proof
        if ($LASTEXITCODE -ne 0) { throw 'Translation signing refused.' }
    } finally { $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $null }
    $pending = @{ $manifestName = $candidate; $proofName = $proof }
    & $verify -Files $pending -PublicKeyPath $publicPath
    $hashes = @{ $manifestName = (Get-Sha256Lower $candidate); $proofName = (Get-Sha256Lower $proof) }
    $record = New-BetaRecord $tag $head $hashes[$manifestName] $hashes[$proofName] $assets
    Assert-CurrentHead $head
    $journalId = ''
    try {
        $entry = New-GitObject 'tags' @{ tag=$tag; type='commit'; object=$head; message=$record }
        if ($entry.sha -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Invalid journal object.' }
        $journalId = $entry.sha
        $ref = New-GitObject 'refs' @{ ref="refs/tags/$tag"; sha=$journalId }
        if ($ref.ref -cne "refs/tags/$tag" -or $ref.object.sha -cne $journalId) { throw 'Tag reservation failed.' }
        Assert-BetaState $tag $record $journalId 'Reserved'
        $paths = @(foreach ($name in Get-JournalNames $tag) { Join-Path $tempDir $name })
        Invoke-Gh (@('release','create',$tag) + $paths + @('--repo',$Repo,'--verify-tag','--prerelease','--latest=false',
            '--title',"ICE AND FLAME Translation $Version BETA",'--notes-file',$notes))
        Assert-BetaState $tag $record $journalId 'Staged'
        $verifyDir = Join-Path $tempDir 'readback'
        $null = New-Item -ItemType Directory -Path $verifyDir
        foreach ($name in Get-JournalNames $tag) {
            Invoke-Gh @('release','download',$tag,'--repo',$Repo,'--pattern',$name,'--dir',$verifyDir)
            if ((Get-Sha256Lower (Join-Path $verifyDir $name)) -cne $assets[$name]) { throw 'Release asset readback mismatch.' }
        }
        Assert-BetaState $tag $record $journalId 'Staged'
        $commit = @{
            Repo=$Repo; Branch=$Branch; Message="Release Beta translation $Version"; Files=$pending
            ExpectedHead=$head; ExpectedHashes=$expectedHashes; CandidateHashes=$hashes; PublicKeyPath=$publicPath
        }
        & (Join-Path $PSScriptRoot 'tools/Commit-RemoteFiles.ps1') @commit
        Assert-BetaState $tag $record $journalId 'Committed'
        Confirm-PublicPair $hashes
        Write-Host "Verified signed Beta translation $Version."
    } catch {
        Write-BetaFailureState $tag $record $journalId
        throw
    }
} finally {
    $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $privatePem
    $privatePem = $null
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}
