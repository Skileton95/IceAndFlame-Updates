# Shared by patcher and translation publication. Compatible with Windows
# PowerShell 5.1 delegates PEM operations to the .NET 10 signer.

function ConvertTo-ManifestRequiredSetting {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    switch ($Value.Trim().ToLowerInvariant()) {
        "true" { return $true }
        "false" { return $false }
        default { throw "MANIFEST_SIGNATURE_REQUIRED must be exactly true or false (or unset)." }
    }
}

function Get-ValidatedManifestSigningKey {
    param(
        [AllowNull()][AllowEmptyString()][string]$PublicKeyPem,
        [AllowNull()][AllowEmptyString()][string]$PrivateKeyPem,
        [Parameter(Mandatory=$true)][string]$SignerProject
    )
    $hasPublic = -not [string]::IsNullOrWhiteSpace($PublicKeyPem)
    $hasPrivate = -not [string]::IsNullOrWhiteSpace($PrivateKeyPem)
    if ($hasPublic -ne $hasPrivate) {
        throw "Both manifest signing keys must be configured together; only one key was provided."
    }
    if (-not $hasPublic) {
        return [pscustomobject]@{ Enabled=$false; PublicKeyPem=""; PublicKeyId="" }
    }
    if ($PublicKeyPem -notmatch '\A\s*-----BEGIN PUBLIC KEY-----\s*[A-Za-z0-9+/=\r\n\t ]+-----END PUBLIC KEY-----\s*\z') {
        throw "The public-key setting must contain only one BEGIN PUBLIC KEY PEM block."
    }
    if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
        throw "The .NET 10 SDK specified in global.json is required to validate manifest signing keys."
    }
    if (-not (Test-Path -LiteralPath $SignerProject -PathType Leaf)) {
        throw "The manifest signing tool project is missing."
    }

    $temporary = Join-Path ([IO.Path]::GetTempPath()) ("WOJD-KeyValidation-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $temporary | Out-Null
    try {
        $publicPath = Join-Path $temporary "public.pem"
        $privatePath = Join-Path $temporary "private.pem"
        $canonicalPath = Join-Path $temporary "canonical-public.pem"
        [IO.File]::WriteAllText($publicPath, $PublicKeyPem, [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($privatePath, $PrivateKeyPem, [Text.UTF8Encoding]::new($false))
        # Capture tool output. Never include key values in command arguments,
        # diagnostics, exceptions, artifacts or logs.
        $validationOutput = & dotnet run --project $SignerProject --configuration Release -- validate-pair $publicPath $privatePath $canonicalPath 2>&1
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $canonicalPath -PathType Leaf)) {
            throw "Manifest signing key validation failed; the keys must be a matching RSA pair of at least 2048 bits."
        }
        $canonical = [IO.File]::ReadAllText($canonicalPath, [Text.Encoding]::UTF8)
        if ($canonical -notmatch '\A\s*-----BEGIN PUBLIC KEY-----\s*[A-Za-z0-9+/=\r\n\t ]+-----END PUBLIC KEY-----\s*\z') {
            throw "The manifest signing tool did not produce a public-only SPKI key."
        }
        $fingerprint = (Get-FileHash -LiteralPath $canonicalPath -Algorithm SHA256).Hash.ToLowerInvariant()
        return [pscustomobject]@{
            Enabled = $true
            PublicKeyPem = $canonical
            PublicKeyId = "rsa-sha256-" + $fingerprint
        }
    }
    finally {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-ManifestPublicationPolicy {
    param(
        [Parameter(Mandatory=$true)]$Manifest,
        [Parameter(Mandatory=$true)]$SigningKey,
        [AllowNull()][AllowEmptyString()][string]$RequiredSetting
    )
    $requested = ConvertTo-ManifestRequiredSetting -Value $RequiredSetting
    $existingRequired = $false
    $existingUrl = ""
    $existingId = ""
    $securityProperty = $Manifest.PSObject.Properties["security"]
    if ($null -ne $securityProperty -and $null -ne $securityProperty.Value) {
        $security = $securityProperty.Value
        $requiredProperty = $security.PSObject.Properties["signatureRequired"]
        if ($null -ne $requiredProperty -and $null -ne $requiredProperty.Value) {
            if ($requiredProperty.Value -isnot [bool]) {
                throw "Existing manifest signatureRequired must be a JSON boolean."
            }
            $existingRequired = [bool]$requiredProperty.Value
        }
        $urlProperty = $security.PSObject.Properties["signatureUrl"]
        $idProperty = $security.PSObject.Properties["publicKeyId"]
        if ($null -ne $urlProperty) { $existingUrl = [string]$urlProperty.Value }
        if ($null -ne $idProperty) { $existingId = [string]$idProperty.Value }
    }
    $hasSigningHistory = $existingRequired -or
        -not [string]::IsNullOrWhiteSpace($existingUrl) -or
        -not [string]::IsNullOrWhiteSpace($existingId)
    $required = $existingRequired -or $requested
    if (-not $SigningKey.Enabled -and ($hasSigningHistory -or $required)) {
        throw "Signing keys are required: this manifest is mandatory-signed, already has signing metadata, or explicitly requests mandatory signatures."
    }
    if ($SigningKey.Enabled -and $existingId.StartsWith("rsa-sha256-", [StringComparison]::Ordinal) -and
        $existingId -ne $SigningKey.PublicKeyId) {
        throw "The manifest signing key changed. Key rotation requires a separate client trust migration."
    }
    $keyId = ""
    if ($SigningKey.Enabled) {
        $keyId = if ([string]::IsNullOrWhiteSpace($existingId)) { $SigningKey.PublicKeyId } else { $existingId }
    }
    return [pscustomobject]@{
        SignManifest = [bool]$SigningKey.Enabled
        SignatureRequired = [bool]$required
        PublicKeyId = $keyId
        HadSigningHistory = [bool]$hasSigningHistory
    }
}

function Set-ManifestPublicationSecurity {
    param(
        [Parameter(Mandatory=$true)]$Manifest,
        [Parameter(Mandatory=$true)]$Policy,
        [Parameter(Mandatory=$true)][string]$SignatureUrl
    )
    if ($Policy.SignManifest) {
        $parsed = $null
        if (-not [Uri]::TryCreate($SignatureUrl, [UriKind]::Absolute, [ref]$parsed) -or
            $parsed.Scheme -ne "https" -or -not [string]::IsNullOrWhiteSpace($parsed.UserInfo)) {
            throw "The manifest signature URL must be an absolute HTTPS URL without user information."
        }
    }
    $security = [pscustomobject]@{
        signatureRequired = [bool]$Policy.SignatureRequired
        signatureUrl = $(if ($Policy.SignManifest) { $SignatureUrl } else { "" })
        publicKeyId = [string]$Policy.PublicKeyId
    }
    $Manifest | Add-Member -NotePropertyName security -NotePropertyValue $security -Force
}
