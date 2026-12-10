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

$Repo = "Skileton95/IceAndFlame-Updates"
$Branch = "main"
$PackageDir = Join-Path $PSScriptRoot "package"

$ManifestName = switch ($Channel) {
    "beta" { "manifest-beta.json" }
    "dev" { "manifest-dev.json" }
    default { "manifest.json" }
}

$TagPrefix = switch ($Channel) {
    "beta" { "translation-beta-" }
    "dev" { "translation-dev-" }
    default { "translation-" }
}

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
    return $Value -match '^\d+\.\d+\.\d+$'
}

function Read-RemoteManifest {
    param([string]$Name = $ManifestName)

    $responseJson = (& gh api "repos/$Repo/contents/${Name}?ref=$Branch")
    if ($LASTEXITCODE -ne 0) { throw "Unable to read $Name from GitHub." }
    $response = $responseJson | ConvertFrom-Json
    $base64 = ([string]$response.content) -replace "\s", ""
    $bytes = [Convert]::FromBase64String($base64)
    return @{
        Sha = [string]$response.sha
        Manifest = (([Text.Encoding]::UTF8.GetString($bytes)) | ConvertFrom-Json)
    }
}

function Get-RemoteFileShaOptional {
    param([string]$Path)
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $json = (& gh api "repos/$Repo/contents/${Path}?ref=$Branch" 2>$null)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$json)) { return "" }
        return [string](($json | ConvertFrom-Json).sha)
    }
    finally { $ErrorActionPreference = $old }
}

function Put-RemoteFile {
    param([string]$Path, [string]$Message, [byte[]]$Bytes, [string]$ExistingSha = "")
    $payload = @{
        message = $Message
        content = [Convert]::ToBase64String($Bytes)
        branch = $Branch
    }
    if (-not [string]::IsNullOrWhiteSpace($ExistingSha)) { $payload.sha = $ExistingSha }
    ($payload | ConvertTo-Json) | gh api --method PUT "repos/$Repo/contents/$Path" --input - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Unable to update '$Path' on GitHub." }
}

function Ensure-Property {
    param($Object, [string]$Name, $DefaultValue)
    if ($null -eq $Object.PSObject.Properties[$Name]) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $DefaultValue
    }
}

function Assert-TranslationManifest {
    param(
        $Manifest,
        [string]$Name,
        [object[]]$ExpectedFiles,
        [string]$ExpectedVersion
    )

    if ($null -eq $Manifest -or $null -eq $Manifest.translation) {
        throw "$Name does not contain translation data."
    }

    if ([string]$Manifest.translation.version -ne $ExpectedVersion) {
        throw "$Name reports translation version $($Manifest.translation.version), expected $ExpectedVersion."
    }

    if ($null -eq $Manifest.translation.files) {
        throw "$Name has null translation.files."
    }

    foreach ($expected in $ExpectedFiles) {
        $entry = $Manifest.translation.files |
            Where-Object { [string]$_.name -eq [string]$expected.InstallName }

        if ($null -eq $entry) {
            throw "$Name is missing '$($expected.InstallName)'."
        }

        if ($null -eq $entry.urls) {
            throw "$Name has null urls for '$($expected.InstallName)'. Expected an array."
        }

        if ([string]$entry.sha256 -ne [string]$expected.Sha256) {
            throw "$Name hash mismatch for '$($expected.InstallName)'."
        }

        $expectedUrl = "https://github.com/$Repo/releases/download/$TagPrefix$ExpectedVersion/$($expected.ReleaseName)"
        if ([string]$entry.url -ne $expectedUrl) {
            throw "$Name URL mismatch for '$($expected.InstallName)'."
        }
    }
}

function Wait-PublicManifest {
    param(
        [string]$Name,
        [object[]]$ExpectedFiles,
        [string]$ExpectedVersion
    )

    $lastError = ""
    for ($attempt = 1; $attempt -le 60; $attempt++) {
        try {
            $cacheBust = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $publicUrl = "https://raw.githubusercontent.com/$Repo/$Branch/${Name}?ts=$cacheBust"
            $publicManifest = Invoke-RestMethod -Uri $publicUrl -Headers @{
                "Cache-Control" = "no-cache, no-store, max-age=0"
                "Pragma" = "no-cache"
            }

            Assert-TranslationManifest -Manifest $publicManifest -Name $Name -ExpectedFiles $ExpectedFiles -ExpectedVersion $ExpectedVersion
            return $true
        }
        catch {
            $lastError = $_.Exception.Message
        }

        Start-Sleep -Seconds 2
    }

    Write-Warning "$Name is committed but the public CDN did not expose the verified version within 120 seconds."
    if (-not [string]::IsNullOrWhiteSpace($lastError)) {
        Write-Host " CDN status: $lastError" -ForegroundColor DarkYellow
    }
    return $false
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor DarkGray
Write-Host " ICE AND FLAME - RELEASE TRANSLATION" -ForegroundColor Green
Write-Host " Channel: $Channel" -ForegroundColor Yellow
Write-Host "==========================================" -ForegroundColor DarkGray

Require-Command "gh"
Write-Step "Checking GitHub authentication"
& gh auth status --hostname github.com
if ($LASTEXITCODE -ne 0) { throw "GitHub CLI is not authenticated. Run: gh auth login" }

if (-not (Test-Path -LiteralPath $PackageDir)) {
    New-Item -ItemType Directory -Path $PackageDir | Out-Null
}

Write-Step "Reading current $ManifestName"
$remote = Read-RemoteManifest
$manifest = $remote.Manifest
$manifestSha = $remote.Sha

if ($null -eq $manifest.translation -or $null -eq $manifest.translation.files) {
    throw "$ManifestName does not contain a valid translation section."
}

# Validate signing for every manifest before uploading or replacing any assets.
# A transition signature is already required by clients that contain the key,
# even while signatureRequired remains false for older-client bootstrap.
$signingKey = Get-ValidatedManifestSigningKey -PublicKeyPem $env:MANIFEST_SIGNING_PUBLIC_KEY_PEM -PrivateKeyPem $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM -SignerProject (Join-Path $PSScriptRoot "tools/ManifestSigner/ManifestSigner.csproj")
$publicationPolicy = Resolve-ManifestPublicationPolicy -Manifest $manifest -SigningKey $signingKey -RequiredSetting $env:MANIFEST_SIGNATURE_REQUIRED
$betaRemotePreflight = $null
$betaPublicationPolicy = $null
if ($Channel -eq "stable") {
    $betaRemotePreflight = Read-RemoteManifest -Name "manifest-beta.json"
    $betaPublicationPolicy = Resolve-ManifestPublicationPolicy -Manifest $betaRemotePreflight.Manifest -SigningKey $signingKey -RequiredSetting $env:MANIFEST_SIGNATURE_REQUIRED
}
$signManifest = $publicationPolicy.SignManifest

$currentVersion = [string]$manifest.translation.version
Write-Host "  Current version: $currentVersion"

if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = (Read-Host "Enter new translation version (example: 0.0.2)").Trim()
}

if (-not (Test-VersionFormat $Version)) { throw "Invalid version '$Version'. Expected format: X.Y.Z." }
if (-not (Test-VersionFormat $MinPatcherVersion)) { throw "Invalid MinPatcherVersion '$MinPatcherVersion'. Expected format: X.Y.Z." }

if (-not $Force -and [version]$Version -le [version]$currentVersion) {
    throw "Version $Version must be newer than current $currentVersion. Use -Force only for an intentional republish."
}

if ([string]::IsNullOrWhiteSpace($ReleaseNotes)) {
    $notesPath = Join-Path $PackageDir "RELEASE_NOTES.txt"
    if (Test-Path -LiteralPath $notesPath -PathType Leaf) {
        $ReleaseNotes = (Get-Content -LiteralPath $notesPath -Raw).Trim()
    }
}
if ([string]::IsNullOrWhiteSpace($ReleaseNotes)) {
    $ReleaseNotes = "Обновление русификатора $Version."
}

Write-Step "Locating package files"
$resolvedFiles = @()
foreach ($required in $RequiredFiles) {
    $source = Resolve-PackageFile -InstallName $required.InstallName -ReleaseName $required.ReleaseName
    $info = Get-Item -LiteralPath $source
    if ($info.Length -le 0) { throw "File '$($info.Name)' is empty." }

    $resolvedFiles += [pscustomobject]@{
        InstallName = $required.InstallName
        ReleaseName = $required.ReleaseName
        Source = $source
        Size = $info.Length
        Sha256 = Get-Sha256Lower $source
    }
}

foreach ($file in $resolvedFiles) {
    Write-Host ("  {0,-20} {1,8:N1} MB  {2}" -f $file.ReleaseName, ($file.Size / 1MB), $file.Sha256)
}

$tag = "$TagPrefix$Version"
$title = switch ($Channel) {
    "beta" { "ICE AND FLAME Translation $Version BETA" }
    "dev" { "ICE AND FLAME Translation $Version DEV" }
    default { "ICE AND FLAME Translation $Version" }
}
$releaseBaseUrl = "https://github.com/$Repo/releases/download/$tag"

# Refuse an accidental version-only release when every package hash is
# identical to the currently published translation. The patcher is content-
# based: identical hashes mean there is nothing to download or replace.
$unchangedPackages = @()
foreach ($file in $resolvedFiles) {
    $currentEntry = $manifest.translation.files |
        Where-Object { [string]$_.name -eq [string]$file.InstallName }

    if ($null -ne $currentEntry -and
        [string]$currentEntry.sha256 -eq [string]$file.Sha256) {
        $unchangedPackages += $file.InstallName
    }
}

if ($unchangedPackages.Count -eq $resolvedFiles.Count -and -not $Force) {
    throw @"
All translation package hashes are identical to the currently published version $currentVersion.
There is no file update for the patcher to install, so users will not see an update prompt.
Replace the files in '$PackageDir' with the new build and publish a new version.
Use -Force only if you intentionally want a metadata-only release.
"@
}

Write-Step "Checking release tag $tag"
$oldPreference = $ErrorActionPreference
try {
    $ErrorActionPreference = "Continue"
    & gh release view $tag --repo $Repo --json tagName 1>$null 2>$null
    $releaseExists = ($LASTEXITCODE -eq 0)
}
finally { $ErrorActionPreference = $oldPreference }

if ($releaseExists -and -not $Force) {
    throw "Release '$tag' already exists. Use -Force only when intentionally republishing it."
}

$tempDir = Join-Path ([IO.Path]::GetTempPath()) ("IceAndFlame-Translation-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempDir | Out-Null

try {
    $assets = @()
    foreach ($file in $resolvedFiles) {
        $assetPath = Join-Path $tempDir $file.ReleaseName
        Copy-Item -LiteralPath $file.Source -Destination $assetPath -Force
        $assets += $assetPath
    }

    Write-Step "Publishing GitHub Release $tag"
    if ($releaseExists) {
        Invoke-Gh (@("release", "upload", $tag) + $assets + @("--repo", $Repo, "--clobber"))
    }
    else {
        $releaseArgs = @("release", "create", $tag) + $assets + @(
            "--repo", $Repo,
            "--target", $Branch,
            "--title", $title,
            "--notes", $ReleaseNotes
        )
        if ($Channel -ne "stable") { $releaseArgs += "--prerelease" }
        Invoke-Gh $releaseArgs
    }

    Write-Step "Verifying release assets"
    $releaseJson = (& gh release view $tag --repo $Repo --json tagName,assets)
    if ($LASTEXITCODE -ne 0) { throw "Unable to read back release '$tag'." }
    $releaseData = $releaseJson | ConvertFrom-Json
    $assetNames = @($releaseData.assets | ForEach-Object { $_.name })
    foreach ($file in $resolvedFiles) {
        if ($assetNames -notcontains $file.ReleaseName) {
            throw "Release verification failed: '$($file.ReleaseName)' is missing."
        }
    }

    $verifyDir = Join-Path $tempDir "verify-assets"
    New-Item -ItemType Directory -Path $verifyDir -Force | Out-Null
    foreach ($file in $resolvedFiles) {
        Invoke-Gh @("release", "download", $tag, "--repo", $Repo, "--pattern", $file.ReleaseName, "--dir", $verifyDir, "--clobber")
        if ((Get-Sha256Lower (Join-Path $verifyDir $file.ReleaseName)) -ne $file.Sha256) { throw "Published asset SHA-256 mismatch." }
    }

    Write-Step "Updating $ManifestName"
    Ensure-Property $manifest "schemaVersion" 3
    Ensure-Property $manifest "channel" $Channel
    Ensure-Property $manifest "security" ([pscustomobject]@{ signatureRequired=$false; signatureUrl=""; publicKeyId="" })
    Ensure-Property $manifest "support" ([pscustomobject]@{ diagnosticsUploadUrl=""; statusUrl="" })
    Ensure-Property $manifest.translation "minPatcherVersion" "0.0.0"
    Ensure-Property $manifest.translation "releaseNotes" ""
    Ensure-Property $manifest.translation "game" ([pscustomobject]@{ minBuild=""; maxBuild=""; blockUnknownBuild=$false })

    $manifest.schemaVersion = 3
    $manifest.channel = $Channel
    $manifest.translation.version = $Version
    $manifest.translation.minPatcherVersion = $MinPatcherVersion
    $manifest.translation.releaseNotes = $ReleaseNotes
    $manifest.translation.game.minBuild = $MinGameBuild
    $manifest.translation.game.maxBuild = $MaxGameBuild
    $manifest.translation.game.blockUnknownBuild = [bool]$BlockUnknownGameBuild

    foreach ($file in $resolvedFiles) {
        $entry = $manifest.translation.files | Where-Object { [string]$_.name -eq [string]$file.InstallName }
        if ($null -eq $entry) { throw "$ManifestName is missing file entry '$($file.InstallName)'." }

        Ensure-Property $entry "urls" @()
        $entry.url = "$releaseBaseUrl/$($file.ReleaseName)"

        $mirror = if ($file.InstallName -eq "~RU_PATCH_1_P.pak") { $PatchMirrorUrl } else { $FontMirrorUrl }
        if ([string]::IsNullOrWhiteSpace($mirror)) {
            $entry.urls = @()
        }
        else {
            $entry.urls = @($mirror.Trim())
        }
        $entry.sha256 = $file.Sha256
    }

    Set-ManifestPublicationSecurity -Manifest $manifest -Policy $publicationPolicy -SignatureUrl "https://raw.githubusercontent.com/$Repo/$Branch/$ManifestName.sig"

    $manifestPath = Join-Path $tempDir $ManifestName
    $json = ($manifest | ConvertTo-Json -Depth 40) + [Environment]::NewLine
    [IO.File]::WriteAllText($manifestPath, $json, [Text.UTF8Encoding]::new($false))

    $localManifestCheck = (Get-Content -LiteralPath $manifestPath -Raw) | ConvertFrom-Json
    Assert-TranslationManifest -Manifest $localManifestCheck -Name $ManifestName -ExpectedFiles $resolvedFiles -ExpectedVersion $Version

    $signaturePath = ""
    if ($signManifest) {
        Write-Step "Signing $ManifestName"
        Require-Command "dotnet"

        $privateKey = Join-Path $tempDir "manifest-private.pem"
        $signaturePath = Join-Path $tempDir "$ManifestName.sig"
        [IO.File]::WriteAllText($privateKey, $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM, [Text.UTF8Encoding]::new($false))

        & dotnet run --project (Join-Path $PSScriptRoot "tools\ManifestSigner\ManifestSigner.csproj") --configuration Release -- sign $privateKey $manifestPath $signaturePath
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $signaturePath)) { throw "Manifest signing failed." }
    }

    $pendingFiles = @{ $ManifestName = $manifestPath }
    $expectedHashes = @{ $ManifestName = $manifestSha }
    if ($signManifest) { $pendingFiles["$ManifestName.sig"] = $signaturePath }

    $manifestNamesToVerify = @($ManifestName)

    if ($Channel -eq "stable") {
        Write-Step "Synchronizing translation to manifest-beta.json"

        $betaName = "manifest-beta.json"
        $betaRemote = $betaRemotePreflight
        $betaManifest = $betaRemote.Manifest

        if ($null -eq $betaManifest.translation) {
            throw "$betaName does not contain a valid translation section."
        }

        # Clone the translation object so Stable and Beta receive exactly the same
        # version, URLs and hashes without changing the Beta patcher channel.
        Set-ManifestPublicationSecurity -Manifest $betaManifest -Policy $betaPublicationPolicy -SignatureUrl "https://raw.githubusercontent.com/$Repo/$Branch/$betaName.sig"
        $betaManifest.translation = (($manifest.translation | ConvertTo-Json -Depth 40) | ConvertFrom-Json)
        $betaManifest.channel = "beta"

        $betaManifestPath = Join-Path $tempDir $betaName
        $betaJson = ($betaManifest | ConvertTo-Json -Depth 40) + [Environment]::NewLine
        [IO.File]::WriteAllText($betaManifestPath, $betaJson, [Text.UTF8Encoding]::new($false))

        $betaLocalCheck = (Get-Content -LiteralPath $betaManifestPath -Raw) | ConvertFrom-Json
        Assert-TranslationManifest -Manifest $betaLocalCheck -Name $betaName -ExpectedFiles $resolvedFiles -ExpectedVersion $Version

        $pendingFiles[$betaName] = $betaManifestPath
        $expectedHashes[$betaName] = $betaRemote.Sha
        if ($signManifest) {
            $betaSignature = Join-Path $tempDir "$betaName.sig"
            & dotnet run --project (Join-Path $PSScriptRoot "tools/ManifestSigner/ManifestSigner.csproj") --configuration Release -- sign $privateKey $betaManifestPath $betaSignature
            if ($LASTEXITCODE -ne 0) { throw "Beta manifest signing failed." }
            $pendingFiles["$betaName.sig"] = $betaSignature
        }
        $manifestNamesToVerify += $betaName
    }

    if ($signManifest) {
        Remove-Item -LiteralPath $privateKey -Force -ErrorAction SilentlyContinue
    }

    $metadataPath = Join-Path $tempDir "translation-manifest.json"
    [IO.File]::WriteAllText($metadataPath, ($manifest.translation | ConvertTo-Json -Depth 40), [Text.UTF8Encoding]::new($false))
    Invoke-Gh @("release", "upload", $tag, $metadataPath, "--repo", $Repo, "--clobber")
    & (Join-Path $PSScriptRoot "tools/Commit-RemoteFiles.ps1") -Repo $Repo -Branch $Branch -Message "Release $Channel translation $Version" -Files $pendingFiles -ExpectedHashes $expectedHashes

    Write-Step "Verifying committed manifests"
    foreach ($name in $manifestNamesToVerify) {
        $remoteCheck = Read-RemoteManifest -Name $name
        Assert-TranslationManifest -Manifest $remoteCheck.Manifest -Name $name -ExpectedFiles $resolvedFiles -ExpectedVersion $Version
        Write-Host " $name verified." -ForegroundColor Green
    }

    Write-Step "Checking public CDN propagation"
    $allPublicVerified = $true
    foreach ($name in $manifestNamesToVerify) {
        if (Wait-PublicManifest -Name $name -ExpectedFiles $resolvedFiles -ExpectedVersion $Version) {
            Write-Host " $name public CDN verified." -ForegroundColor Green
        }
        else {
            $allPublicVerified = $false
        }
    }

    if (-not $allPublicVerified) {
        throw "Release is committed, but public manifest verification is still pending. Do not republish the same version; wait for CDN propagation and verify again."
    }

    Write-Host ""
    Write-Host "==========================================" -ForegroundColor DarkGray
    Write-Host " SUCCESS" -ForegroundColor Green
    Write-Host "==========================================" -ForegroundColor DarkGray
    Write-Host " Channel:             $Channel"
    Write-Host " Translation version: $Version"
    Write-Host " Release tag:         $tag"
    Write-Host " Minimum patcher:     $MinPatcherVersion"
    Write-Host " Game range:          $MinGameBuild .. $MaxGameBuild"
    Write-Host " Manifest:            $ManifestName"
    if ($Channel -eq "stable") {
        Write-Host " Beta manifest:       synchronized"
    }
    Write-Host " Manifest signed:     $signManifest"
    Write-Host ""
}
finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

