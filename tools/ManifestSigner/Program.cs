using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

if (args.Length != 4 ||
    (!string.Equals(args[0], "sign", StringComparison.OrdinalIgnoreCase) &&
     !string.Equals(args[0], "validate-pair", StringComparison.OrdinalIgnoreCase)))
{
    Console.Error.WriteLine("Usage: ManifestSigner sign <private-key.pem> <input.json> <output.sig>");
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
        if (!Regex.IsMatch(publicPem,
                @"\A\s*-----BEGIN PUBLIC KEY-----\s*[A-Za-z0-9+/=\r\n\t ]+-----END PUBLIC KEY-----\s*\z"))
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

