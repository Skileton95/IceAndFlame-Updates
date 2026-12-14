# Windows PowerShell 5.1 and pwsh. Only a public trust anchor is accepted.
param(
    [Parameter(Mandatory)][hashtable]$Files,
    [string]$PublicKeyPath = "",
    [string]$Signer = (Join-Path $PSScriptRoot "ManifestSigner/bin/Release/net10.0/ManifestSigner.dll")
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$Files.Count) { throw 'Empty publication.' }
foreach ($path in $Files.Keys) {
    if ($path -cnotmatch '\Amanifest(?:-beta)?\.json(?:\.sig)?\z') { throw 'Unexpected publication file.' }
    if ($path.EndsWith('.sig')) {
        if (!$Files.ContainsKey($path.Substring(0,$path.Length-4))) { throw 'Orphan manifest proof.' }
        continue
    }
    $channel = if ($path -ceq 'manifest-beta.json') { 'beta' } else { 'stable' }
    $params = @($Signer, 'validate-manifest', $channel, $Files[$path])
    if ($Files.ContainsKey("$path.sig")) {
        if (!$PublicKeyPath) { throw 'A trusted public key is required.' }
        $params += @($PublicKeyPath, $Files["$path.sig"])
    } elseif ($PublicKeyPath) { throw 'Missing detached proof.' }
    & dotnet @params
    if ($LASTEXITCODE -ne 0) { throw "Manifest validation failed for $path." }
}
