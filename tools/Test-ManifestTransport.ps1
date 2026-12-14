#requires -Version 5.1
# Run only from Test-ManifestPublication in an isolated child with its disposable key.
param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Signer)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$runtime = (Get-Command dotnet -CommandType Application | Select-Object -First 1).Source
$env:PATH = ''
$testAssembly = $Signer
$ephemeral = $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM
$env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $null
$env:MANIFEST_SIGNING_PUBLIC_KEY_PEM = [IO.File]::ReadAllText("$Root/key.pem")
$env:MANIFEST_SIGNATURE_REQUIRED = $env:GH_TOKEN = $env:GITHUB_TOKEN = $null
$encoding = [Text.UTF8Encoding]::new($false,$true)
$oldHead = 'a'*40
$newHead = 'b'*40
$tagObject = 'c'*40
$testTag = 'translation-beta-100.0.1'
$testRepo = 'Skileton95/IceAndFlame-Updates'
$note = [string][char]0x0416 + ' "test"' + [char]13 + [char]10 + 'line' + [char]10
. "$PSScriptRoot/BetaJournal.ps1"

function Require([bool]$Ok,[string]$Label) { if (!$Ok) { throw "Test failed: $Label" } }
function New-Mock([string]$Mode) {
    @{
        mode=$Mode; head=$oldHead; blobs=@{}; pair=@{}; writes=@(); assets=@{}
        proofReads=0; scans=0; receipt=$null; ref=$null; release=$null; cdn=0; sign=0; reads=0
    }
}
function dotnet {
    if ($args[0] -eq 'build') { $global:LASTEXITCODE = 0; return }
    if ($args[1] -notin 'validate-manifest','check-contract','sign-translation') { throw 'Unexpected signer operation.' }
    if ($args[1] -eq 'sign-translation') {
        $mock.sign++
        if ($mock.mode -in 'inherit','weaken','extension') {
            $candidateData = [IO.File]::ReadAllText($args[5]) | ConvertFrom-Json
            if ($mock.mode -eq 'inherit') { $candidateData.patcher.sha256 = 'f'*64 }
            if ($mock.mode -eq 'weaken') { $candidateData.security.signatureRequired = $false }
            if ($mock.mode -eq 'extension') { $candidateData.translation | Add-Member unexpected 'changed' }
            [IO.File]::WriteAllText($args[5],($candidateData | ConvertTo-Json -Depth 30),$encoding)
        }
    } else { Require (!$env:MANIFEST_SIGNING_PRIVATE_KEY_PEM) 'unnecessary private key in child process' }
    $rest = $args[1..($args.Length-1)]
    & $runtime $testAssembly @rest
}

function Read-Mock([string]$Path) {
    Require (!$env:MANIFEST_SIGNING_PRIVATE_KEY_PEM) 'private key in HTTP client'
    $mock.reads++
    switch -Regex ($Path) {
        '^git/ref/heads/main$' {
            if ($mock.mode -eq 'swap') { [IO.File]::Copy("$Root/CRLF.sig", "$Root/proof.tmp", $true) }
            if ($mock.mode -eq 'advance' -and $mock.sign) { $mock.head = 'e'*40 }
            return @{object=@{sha=$mock.head}}
        }
        '^git/ref/tags/translation-beta-100\.0\.1$' {
            if ($mock.mode -eq 'existing') { return @{ref="refs/tags/$testTag";object=@{type='commit';sha=$oldHead}} }
            return $mock.ref
        }
        '^releases/tags/translation-beta-100\.0\.1$' { return $mock.release }
        '^git/tags/c{40}$' { return $mock.receipt }
        '^git/commits/b{40}$' { return @{parents=@(@{sha=$oldHead})} }
        '^contents/(manifest-beta\.json(?:\.sig)?)\?ref=(a{40}|b{40})$' {
            $leaf = $Matches[1]
            $refId = $Matches[2]
            if ($refId -ceq $oldHead) {
                $fixture = if ($mock.mode -eq 'transition') { 'LF' } else { 'CRLF' }
                if ($leaf.EndsWith('.sig')) {
                    $mock.proofReads++
                    $data = [IO.File]::ReadAllBytes("$Root/$fixture.sig")
                    if ($mock.mode -eq 'bad-proof') { $data = $encoding.GetBytes('QQ==') }
                } else {
                    $data = [IO.File]::ReadAllBytes("$Root/$fixture.json")
                    if ($mock.mode -eq 'base') { $data = [byte[]]($data + [byte]32) }
                }
                $value = [Convert]::ToBase64String($data)
            } else {
                $value = $mock.pair[$leaf]
                if ($mock.mode -eq 'post-change') { $value = 'QQ==' }
            }
            return @{type='file'; path=$leaf; encoding='base64'; content=$value; sha=('d'*40)}
        }
        '^git/blobs/([a-f0-9]{40})$' {
            $oid = $Matches[1]
            $value = $mock.blobs[$oid]
            if ($mock.mode -eq 'corrupt') { $value = 'QQ==' }
            return @{sha=$oid;encoding='base64';content=$value}
        }
        default { throw "Unexpected read $Path" }
    }
}
function Invoke-RestMethod($Uri,$Headers,$MaximumRedirection,$TimeoutSec,$ErrorAction) {
    $prefix = "https://api.github.com/repos/$testRepo/"
    Require ($Uri.StartsWith($prefix) -and $MaximumRedirection -eq 0) 'unexpected GitHub origin'
    Read-Mock $Uri.Substring($prefix.Length)
}
function Invoke-WebRequest($Uri,[switch]$UseBasicParsing,$TimeoutSec,$OutFile,$ErrorAction) {
    if ($Uri -cnotmatch '^https://raw\.githubusercontent\.com/Skileton95/IceAndFlame-Updates/main/(manifest-beta\.json(?:\.sig)?)\?ts=[0-9]+$') {
        throw 'Unexpected CDN request.'
    }
    $data = [Convert]::FromBase64String($mock.pair[$Matches[1]])
    $mock.cdn++
    if ($mock.mode -eq 'cdn-lag' -and $mock.cdn -eq 2) { $data = [byte[]](1,2) }
    [IO.File]::WriteAllBytes($OutFile,$data)
}
function Start-Sleep { }
function gh {
    Require (!$env:MANIFEST_SIGNING_PRIVATE_KEY_PEM) 'private key inherited by gh'
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'auth') { return }
    if ($args[0] -eq 'release') {
        Require ($args[2] -ceq $testTag -and $args -contains $testRepo -and $args -notcontains '--clobber') 'immutable Beta release'
        if ($args[1] -eq 'create') {
            $mock.writes += 'release'
            Require ($mock.ref -and ($args -contains '--verify-tag') -and ($args -contains '--prerelease') -and
                ($args -contains '--latest=false') -and !$mock.release) 'fresh prerelease with reserved tag'
            $mock.release = @{tag_name=$testTag;prerelease=$true;draft=$false;assets=@()}
            foreach ($path in $args[3..5]) {
                $leaf = [IO.Path]::GetFileName($path)
                $mock.assets[$leaf] = [IO.File]::ReadAllBytes($path)
                $digest = Get-JournalHash $mock.assets[$leaf]
                $mock.release.assets += @{name=$leaf; state='uploaded';digest="sha256:$digest"}
                if ($mock.mode -eq 'partial') { throw 'Simulated interruption.' }
            }
            return
        }
        if ($args[1] -eq 'download') {
            $leaf = $args[6]
            $mock.scans++
            $data = $mock.assets[$leaf]
            if ($mock.mode -eq 'metadata' -and $leaf -ceq 'translation-manifest.json') { $data=[byte[]](1,2) }
            [IO.File]::WriteAllBytes((Join-Path $args[8] $leaf),$data)
            return
        }
        throw 'Unexpected release mutation.'
    }
    Require ($args[0] -eq 'api') 'gh api'
    if ($args[1] -ne '--method') {
        $prefix = "repos/$testRepo/"
        Require ($args[1].StartsWith($prefix)) 'expected repo'
        return (Read-Mock $args[1].Substring($prefix.Length) | ConvertTo-Json -Depth 10 -Compress)
    }
    Require ($args[2] -ceq 'POST' -and $args[4] -eq '--input' -and $args[5] -ne '-') 'POST from request file'
    $payload = $encoding.GetString([IO.File]::ReadAllBytes($args[5])) | ConvertFrom-Json
    switch ($args[3]) {
        "repos/$testRepo/git/tags" {
            $mock.writes += 'journal'
            Require ($payload.tag -ceq $testTag -and $payload.object -ceq $oldHead -and $payload.type -ceq 'commit') 'journal parent'
            $mock.receipt = @{tag=$testTag;sha=$tagObject;message=$payload.message;object=@{sha=$oldHead;type='commit'}}
            return (@{sha=$tagObject} | ConvertTo-Json -Compress)
        }
        "repos/$testRepo/git/refs" {
            $mock.writes += 'ref'
            Require ($payload.ref -ceq "refs/tags/$testTag" -and $payload.sha -ceq $tagObject -and !$mock.ref) 'new tag only'
            if ($mock.mode -eq 'collision') { throw 'Simulated tag collision.' }
            $mock.ref = @{ref=$payload.ref;object=@{sha=$tagObject;type='tag'}}
            if ($mock.mode -eq 'lost-ref') { throw 'Lost tag response.' }
            return ($mock.ref | ConvertTo-Json -Compress)
        }
        "repos/$testRepo/git/blobs" {
            $mock.writes += 'blob'
            Require ($payload.encoding -ceq 'base64') 'blob encoding'
            $data = [Convert]::FromBase64String($payload.content)
            $sha = [Security.Cryptography.SHA1]::Create()
            try { $oid = -join ($sha.ComputeHash([byte[]]($encoding.GetBytes("blob $($data.Length)" + [char]0) + $data)) | ForEach-Object { $_.ToString('x2') }) }
            finally { $sha.Dispose() }
            $mock.blobs[$oid] = $payload.content
            if ($mock.mode -eq 'oid') { $oid = '0'*40 }
            return (@{sha=$oid} | ConvertTo-Json -Compress)
        }
        'graphql' {
            $mock.writes += 'cas'
            $mutation = $payload.variables.input
            Require ($mutation.expectedHeadOid -ceq $oldHead -and $mutation.branch.branchName -ceq 'main' -and
                $mutation.branch.repositoryNameWithOwner -ceq $testRepo -and $mutation.fileChanges.additions.Count -eq 2) 'atomic head and pair'
            Require (($mutation.fileChanges.additions.path -join ',') -ceq 'manifest-beta.json,manifest-beta.json.sig') 'Beta files only'
            if ($mock.mode -eq 'conflict') { return '{"errors":[{"message":"head changed"}]}' }
            if ($mock.sign) { Require ($mock.scans -eq 3) 'all assets verified before commit' }
            else { Require ($mutation.message.headline -ceq $note) 'UTF-8 request payload' }
            foreach ($item in $mutation.fileChanges.additions) {
                Require ($mock.blobs.Values -ccontains $item.contents) 'verified bytes only'
                $mock.pair[$item.path] = $item.contents
            }
            $mock.head = $newHead
            if ($mock.mode -eq 'lost-commit') { throw 'Lost commit response.' }
            return (@{data=@{createCommitOnBranch=@{commit=@{oid=$newHead}}}} | ConvertTo-Json -Depth 10 -Compress)
        }
        default { throw 'Unexpected Git write.' }
    }
}
foreach ($mode in 'LF','CRLF','corrupt','oid','swap','wrong-proof','missing') {
    $mock = New-Mock $mode
    $style = if ($mode -eq 'CRLF') { 'CRLF' } else { 'LF' }
    $pair = @{ 'manifest-beta.json'="$Root/$style.json"; 'manifest-beta.json.sig'="$Root/proof.tmp" }
    $proof = if ($mode -eq 'wrong-proof') { 'CRLF' } else { $style }
    [IO.File]::Copy("$Root/$proof.sig","$Root/proof.tmp",$true)
    $baseHashes = @{}
    $candidateHashes = @{}
    foreach ($name in $pair.Keys) {
        $baseHashes[$name] = 'd'*40
        $candidateHashes[$name] = Get-JournalHash ([IO.File]::ReadAllBytes($pair[$name]))
    }
    if ($mode -eq 'missing') { $pair.Remove('manifest-beta.json.sig') }
    $failure = ''
    try {
        $params = @{
            Repo=$testRepo; Message=$note; Files=$pair; PublicKeyPath="$Root/key.pem"
            ExpectedHead=$oldHead; ExpectedHashes=$baseHashes; CandidateHashes=$candidateHashes
        }
        & "$PSScriptRoot/Commit-RemoteFiles.ps1" @params
    } catch { $failure = $_.Exception.Message }
    if ($mode -in 'LF','CRLF') {
        Require (!$failure -and ($mock.writes -join ',') -ceq 'blob,blob,cas') "roundtrip $mode $failure"
        foreach ($name in $pair.Keys) {
            Require ($mock.pair[$name] -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes($pair[$name]))) 'exact bytes'
        }
    } else {
        $reason = @{corrupt='readback mismatch';oid='Unexpected blob ID';swap='changed after preflight';'wrong-proof'='validation failed';missing='signed Beta pair'}
        Require ($failure -match $reason[$mode] -and $mock.head -ceq $oldHead -and $mock.writes -notcontains 'cas') "bad failure $mode $failure"
        if ($mode -eq 'swap') { Require ($mock.writes.Count -eq 2) 'proof bytes checked after preflight' }
        if ($mode -in 'missing','wrong-proof') { Require (!$mock.writes.Count) 'bad input reached Git' }
    }
}

# Isolated checkout and fake packages, exercising the real signer and script.
$fixtureRoot = Join-Path $Root ("test-" + [guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Path "$fixtureRoot/tools","$fixtureRoot/package"
Copy-Item -LiteralPath "$PSScriptRoot/../RELEASE_TRANSLATION.ps1" -Destination $fixtureRoot
foreach ($file in 'Assert-ManifestFiles','ManifestPublicationPolicy','BetaJournal','Commit-RemoteFiles') {
    Copy-Item -LiteralPath "$PSScriptRoot/$file.ps1" -Destination "$fixtureRoot/tools"
}
foreach ($item in 'RU_PATCH_1_P.pak','RU_QFONT.pak','RELEASE_NOTES.txt') {
    [IO.File]::WriteAllText("$fixtureRoot/package/$item",$note,$encoding)
}
$cases = @(
    @('stable','Stable publication is disabled','',''),
    @('version','newer translation','',''),
    @('existing','Existing Beta publication','',''),
    @('base','Manifest validation failed','',''),
    @('bad-proof','Manifest validation failed','',''),
    @('wrong-key','signing refused','',''),
    @('policy','cannot change Beta signing policy','',''),
    @('mirror','Candidate contract rejected','',''),
    @('inherit','signing refused','',''),
    @('weaken','signing refused','',''),
    @('extension','signing refused','',''),
    @('advance','Updates changed','',''),
    @('collision','tag collision','journal,ref','Unreserved'),
    @('lost-ref','Lost tag response','journal,ref','Reserved'),
    @('partial','interruption','journal,ref,release','Partial'),
    @('metadata','asset readback mismatch','journal,ref,release','Staged'),
    @('conflict','Atomic Beta commit rejected','journal,ref,release,blob,blob,cas','Staged'),
    @('post-change','Unexpected published Beta pair','journal,ref,release,blob,blob,cas','Diverged'),
    @('lost-commit','Lost commit response','journal,ref,release,blob,blob,cas','Committed'),
    @('cdn-lag','','journal,ref,release,blob,blob,cas','Committed'),
    @('transition','','journal,ref,release,blob,blob,cas','Committed'),
    @('success','','journal,ref,release,blob,blob,cas','Committed')
)
foreach ($case in $cases) {
    $mode = $case[0]
    $mock = New-Mock $mode
    $options = @{ Channel='beta'; Version='100.0.1'; PatchMirrorUrl='https://test.invalid/a'; Force=$true }
    if ($mode -eq 'stable') { $options.Channel='stable' }
    if ($mode -eq 'version') { $options.Version='0.0.1' }
    if ($mode -eq 'mirror') { $options.PatchMirrorUrl='http://test.invalid/a' }
    if ($mode -eq 'policy') { $env:MANIFEST_SIGNATURE_REQUIRED='false' }
    $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $ephemeral
    if ($mode -eq 'wrong-key') { $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = 'invalid test key' }
    $failure = ''
    try { & "$fixtureRoot/RELEASE_TRANSLATION.ps1" @options 1> $null 3> $null 6> $null }
    catch { $failure = $_.Exception.Message }
    finally { $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM=$env:MANIFEST_SIGNATURE_REQUIRED=$null }
    if ($failure -notmatch $case[1] -or (!$case[1] -and $failure) -or ($mock.writes -join ',') -cne $case[2]) {
        throw "Unexpected result for $mode. $failure Writes: $($mock.writes -join ',')"
    }
    if ($case[3]) {
        Require ((Get-BetaPublicationState $testTag) -ceq $case[3]) "public state $mode"
        Require (($mock.writes -join ',') -ceq $case[2]) 'recovery must be read only'
    }
    if ($mode -in 'lost-ref','partial','metadata','conflict','lost-commit') {
        $before = $mock.writes.Count
        $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $ephemeral
        $failure = ''
        try { & "$fixtureRoot/RELEASE_TRANSLATION.ps1" @options 1> $null 3> $null 6> $null }
        catch { $failure = $_.Exception.Message }
        finally { $env:MANIFEST_SIGNING_PRIVATE_KEY_PEM = $null }
        Require ($failure -match 'Existing Beta publication|newer translation' -and
            $mock.writes.Count -eq $before -and $mock.sign -eq 1) "unsafe replay $mode"
    }
    if ($mode -eq 'stable') { Require (!$mock.reads) 'Stable touched' }
    if ($mode -eq 'cdn-lag') { Require ($mock.cdn -eq 4) 'delayed proof propagation' }
    if (!$case[1]) {
        $json = $encoding.GetString([Convert]::FromBase64String($mock.pair['manifest-beta.json'])) | ConvertFrom-Json
        Require ($json.security.signatureRequired -eq ($mode -ne 'transition')) 'inherited signing policy'
        Require ($json.translation.releaseNotes -ceq $note.Trim()) 'UTF-8 release notes'
        Require ($json.translation.version -ceq '100.0.1' -and !$json.translation.game.blockUnknownBuild) 'translation metadata'
    }
}
Write-Host "PASS PowerShell $($PSVersionTable.PSVersion) transport (7), Beta publication ($($cases.Count)), replay (5), no network."
