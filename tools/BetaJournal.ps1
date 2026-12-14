# Windows PowerShell 5.1 and pwsh. The annotated tag is the durable intent log.
# Inspection is read-only. Journal evidence never authorizes signing or a retry.
param([string]$InspectTag)

function Get-JournalData([string]$Path, [switch]$Optional) {
    try {
        Invoke-RestMethod -Uri "https://api.github.com/repos/Skileton95/IceAndFlame-Updates/$Path" -Headers @{ Accept='application/vnd.github+json' } -MaximumRedirection 0 -TimeoutSec 60 -ErrorAction Stop
    } catch {
        if ($Optional -and $_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { return }
        throw 'Public GitHub read failed. Do not retry publication.'
    }
}

function Get-JournalNames([string]$Tag) {
    if ($Tag -cnotmatch '\A(patcher|translation)-beta-[0-9]+\.[0-9]+\.[0-9]+\z') { throw 'Expected a versioned Beta tag.' }
    if ($Tag.StartsWith('patcher-')) { return 'WOJDPatcher-Beta.exe' }
    'RU_PATCH_1_P.pak','RU_QFONT.pak','translation-manifest.json'
}

function Get-JournalHash([byte[]]$Bytes) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($algorithm.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}

function New-BetaRecord([string]$Tag, [string]$Head, [string]$ManifestHash, [string]$ProofHash, [hashtable]$Assets) {
    $names = @(Get-JournalNames $Tag)
    if ($Head -cnotmatch '\A[0-9a-f]{40}\z' -or $names.Count -ne $Assets.Count) { throw 'Invalid journal input.' }
    $values = @($ManifestHash,$ProofHash) + @(foreach ($name in $names) { [string]$Assets[$name] })
    foreach ($value in $values) {
        if ($value -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Invalid journal digest.' }
    }
    (@('WOJD-Beta-1',$Tag,$Head) + $values) -join ' '
}

function Get-BetaPublicationState([string]$Tag, [string]$ExpectedRecord = '', [string]$ExpectedObject = '') {
    $names = @(Get-JournalNames $Tag)
    $ref = Get-JournalData "git/ref/tags/$Tag" -Optional
    $release = Get-JournalData "releases/tags/$Tag" -Optional
    if (!$ref) {
        if ($release) { return 'Diverged' }
        return 'Unreserved'
    }
    if ($ref.ref -cne "refs/tags/$Tag" -or $ref.object.type -cne 'tag' -or
        $ref.object.sha -cnotmatch '\A[0-9a-f]{40}\z' -or
        ($ExpectedObject -and $ref.object.sha -cne $ExpectedObject)) { return 'Diverged' }
    $entry = Get-JournalData "git/tags/$($ref.object.sha)"
    $message = $entry.message.TrimEnd([char[]]@(13,10))
    $fields = $message.Split(' ')
    if ($entry.sha -cne $ref.object.sha -or $entry.tag -cne $Tag -or $entry.object.type -cne 'commit' -or
        ($ExpectedRecord -and $ExpectedRecord -cne $message) -or $fields.Count -ne (5 + $names.Count)) { return 'Diverged' }
    $assets = @{}
    if ($entry.object.sha -cnotmatch '\A[0-9a-f]{40}\z') { return 'Diverged' }
    foreach ($hash in $fields[3..($fields.Count-1)]) {
        if ($hash -cnotmatch '\A[0-9a-f]{64}\z') { return 'Diverged' }
    }
    for ($i=0; $i -lt $names.Count; $i++) { $assets[$names[$i]] = $fields[5+$i] }
    $base = $entry.object.sha
    if ((New-BetaRecord $Tag $base $fields[3] $fields[4] $assets) -cne $message) { return 'Diverged' }
    $head = (Get-JournalData 'git/ref/heads/main').object.sha
    if ($head -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Invalid public head.' }
    if (!$release) {
        if ($head -cne $base) { return 'Diverged' }
        return 'Reserved'
    }
    if ($release.tag_name -cne $Tag -or $release.prerelease -ne $true -or $release.draft -ne $false) { return 'Diverged' }
    foreach ($item in $release.assets) {
        if ($item.name -cnotin $names -or !$assets.ContainsKey($item.name) -or
            $item.state -cne 'uploaded' -or $item.digest -cne "sha256:$($assets[$item.name])") { return 'Diverged' }
        $assets.Remove($item.name)
    }
    if ($head -ceq $base) {
        if ($assets.Count) { return 'Partial' }
        return 'Staged'
    }
    if ($assets.Count) { return 'Diverged' }
    $commit = Get-JournalData "git/commits/$head"
    if ($commit.parents.Count -ne 1 -or $commit.parents[0].sha -cne $base) { return 'Diverged' }
    $i = 3
    foreach ($name in 'manifest-beta.json','manifest-beta.json.sig') {
        $file = Get-JournalData "contents/${name}?ref=$head"
        if ($file.path -cne $name -or $file.type -cne 'file' -or $file.encoding -cne 'base64' -or
            (Get-JournalHash ([Convert]::FromBase64String($file.content))) -cne $fields[$i]) { return 'Diverged' }
        $i++
    }
    if ((Get-JournalData 'git/ref/heads/main').object.sha -cne $head) { return 'Diverged' }
    'Committed'
}

function Assert-BetaState([string]$Tag, [string]$Record, [string]$ObjectId, [string]$State) {
    if ((Get-BetaPublicationState $Tag $Record $ObjectId) -cne $State) { throw "Beta journal did not confirm $State." }
}

function Write-BetaFailureState([string]$Tag, [string]$Record, [string]$ObjectId) {
    try { $state = Get-BetaPublicationState $Tag $Record $ObjectId }
    catch { $state = 'Indeterminate' }
    Write-Warning "Beta journal $Tag = $state. Do not overwrite or automatically retry."
}

if ($InspectTag) {
    $ErrorActionPreference = 'Stop'
    Get-BetaPublicationState $InspectTag
}
