using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

if (args.Length == 3 && args[0] == "test-beta-catalog")
{
    IceAndFlame.BetaCatalogLab.Run(args[1], args[2]);
    return 0;
}

// Never let a stale signature or a changed inherited section authorize a new
// translation. Verify and sign the very same in-memory byte arrays.
if (args.Length == 6 && args[0] == "sign-translation")
{
    try
    {
        var source = await File.ReadAllBytesAsync(args[2]);
        var candidate = await File.ReadAllBytesAsync(args[4]);
        var id = IceAndFlame.ManifestContract.ValidatePublication(source, "beta");
        var newId = IceAndFlame.ManifestContract.ValidatePublication(candidate, "beta");
        var pem = await File.ReadAllTextAsync(args[1], Encoding.UTF8);
        var previousProof = Convert.FromBase64String(Encoding.ASCII.GetString(await File.ReadAllBytesAsync(args[3])));
        using var verifier = TrustedKey(pem, id);
        if (newId != id || !verifier.VerifyData(source, previousProof, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1))
            throw new InvalidDataException("Untrusted Beta base.");
        IceAndFlame.BetaChanges.Check(source, candidate, "translation");
        var secret = Environment.GetEnvironmentVariable("MANIFEST_SIGNING_PRIVATE_KEY_PEM");
        Environment.SetEnvironmentVariable("MANIFEST_SIGNING_PRIVATE_KEY_PEM", null);
        using var signingKey = RSA.Create();
        signingKey.ImportFromPem(secret ?? "");
        var signed = signingKey.SignData(candidate, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        if (!verifier.VerifyData(candidate, signed, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1))
            throw new InvalidDataException("Signing identity mismatch.");
        await File.WriteAllTextAsync(args[5], Convert.ToBase64String(signed), new UTF8Encoding(false));
        return 0;
    }
    catch
    {
        Console.Error.WriteLine("Translation signing failed. Check the trusted base, allowed changes and key pair.");
        return 1;
    }
}

if ((args.Length is 3 or 5 && args[0] == "validate-manifest") ||
    (args.Length == 3 && args[0] == "check-contract"))
{
    try
    {
        var bytes = await File.ReadAllBytesAsync(args[2]);
        var id = IceAndFlame.ManifestContract.ValidatePublication(bytes, args[1]);
        // Check the raw input before PowerShell can fold duplicate JSON keys.
        // This read-only operation is not a signature or authorization check.
        if (args[0] == "check-contract") return 0;
        if ((id.Length != 0) != (args.Length == 5))
            throw new InvalidDataException("A signed manifest and its proof must be supplied together.");
        if (args.Length == 5)
        {
            var pem = await File.ReadAllTextAsync(args[3], Encoding.UTF8);
            using var verifier = TrustedKey(pem, id);
            var proof = Convert.FromBase64String(Encoding.ASCII.GetString(await File.ReadAllBytesAsync(args[4])));
            if (!verifier.VerifyData(bytes, proof, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1))
                throw new InvalidDataException("Manifest signature verification failed.");
        }
        Console.WriteLine("Manifest verified.");
        return 0;
    }
    catch (InvalidDataException ex)
    {
        Console.Error.WriteLine(ex.Message);
        return 1;
    }
    catch
    {
        Console.Error.WriteLine("Cannot validate manifest, public key or proof.");
        return 1;
    }
}

static RSA TrustedKey(string pem, string id)
{
    if (!IsPublicKey(pem)) throw new InvalidDataException("Expected a single public key.");
    var verifier = RSA.Create();
    try
    {
        verifier.ImportFromPem(pem);
        var canonical = Encoding.UTF8.GetBytes(verifier.ExportSubjectPublicKeyInfoPem());
        var expected = "rsa-sha256-" + Convert.ToHexString(SHA256.HashData(canonical)).ToLowerInvariant();
        if (verifier.KeySize < 2048 || id != expected) throw new InvalidDataException("Untrusted signing identity.");
        return verifier;
    }
    catch
    {
        verifier.Dispose();
        throw;
    }
}

static bool IsPublicKey(string pem) => Regex.IsMatch(pem,
    @"\A\s*-----BEGIN PUBLIC KEY-----\s*[A-Za-z0-9+/=\r\n\t ]+-----END PUBLIC KEY-----\s*\z");

if (args.Length != 4 ||
    (!string.Equals(args[0], "sign", StringComparison.OrdinalIgnoreCase) &&
     !string.Equals(args[0], "validate-pair", StringComparison.OrdinalIgnoreCase)))
{
    Console.Error.WriteLine("Usage: ManifestSigner sign <private-key.pem> <input.json> <output.sig>");
    Console.Error.WriteLine("       ManifestSigner validate-manifest <channel> <file.json> [<public.pem> <file.sig>]");
    Console.Error.WriteLine("       ManifestSigner check-contract <channel> <file.json>");
    Console.Error.WriteLine("       ManifestSigner sign-translation <public.pem> <base.json> <base.sig> <candidate.json> <candidate.sig>");
    Console.Error.WriteLine("       ManifestSigner validate-pair <public-key.pem> <private-key.pem> <canonical-public.pem>");
    return 2;
}

try
{
    if (string.Equals(args[0], "validate-pair", StringComparison.OrdinalIgnoreCase))
    {
        var publicPem = await File.ReadAllTextAsync(args[1], Encoding.UTF8);
        var privatePem = await File.ReadAllTextAsync(args[2], Encoding.UTF8);
        // Only a single public SPKI PEM is eligible to become an embedded trust
        // anchor. A private key or mixed PEM input must never enter the binary.
        if (!IsPublicKey(publicPem))
            throw new InvalidDataException("A single public SPKI PEM is required.");
        if (!privatePem.Contains("-----BEGIN PRIVATE KEY-----", StringComparison.Ordinal) &&
            !privatePem.Contains("-----BEGIN RSA PRIVATE KEY-----", StringComparison.Ordinal))
            throw new InvalidDataException("A private RSA signing key is required.");

        using var publicKey = RSA.Create();
        using var privateKey = RSA.Create();
        publicKey.ImportFromPem(publicPem);
        privateKey.ImportFromPem(privatePem);
        if (publicKey.KeySize < 2048 || privateKey.KeySize < 2048)
            throw new InvalidDataException("RSA signing keys must contain at least 2048 bits.");
        var proof = RandomNumberGenerator.GetBytes(32);
        var proofSignature = privateKey.SignData(proof, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        if (!publicKey.VerifyData(proof, proofSignature, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1))
            throw new InvalidDataException("The manifest signing keys do not form a pair.");

        // Export from a public-only RSA instance, never from the private input.
        await File.WriteAllTextAsync(args[3], publicKey.ExportSubjectPublicKeyInfoPem(), new UTF8Encoding(false));
        Console.WriteLine("Manifest signing key pair: OK");
        return 0;
    }

    var privateSigningPem = await File.ReadAllTextAsync(args[1], Encoding.UTF8);
    var data = await File.ReadAllBytesAsync(args[2]);
    using var rsa = RSA.Create();
    rsa.ImportFromPem(privateSigningPem);
    var signature = rsa.SignData(data, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
    await File.WriteAllTextAsync(args[3], Convert.ToBase64String(signature), new UTF8Encoding(false));
    Console.WriteLine("Manifest signed.");
    return 0;
}
catch
{
    // Do not echo key material or provider exception text into workflow logs.
    Console.Error.WriteLine("Manifest signing operation failed. Check the key pair, input files and output path.");
    return 1;
}

