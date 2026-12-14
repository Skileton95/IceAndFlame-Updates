using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace IceAndFlame;

// Offline only. No signing credentials, network or release paths.
internal static class BetaCatalogLab
{
    internal static void Run(string sourcePath, string historicalPath)
    {
        var baseline = File.ReadAllBytes(sourcePath);
        var history = File.ReadAllBytes(historicalPath);
        BetaCatalog.Require(BetaCatalog.Hash(baseline) == "a62056a4b38a8be3f792ec4f8cb42f35280ab41bfc9ad5652db74dbaaf953bab" &&
            BetaCatalog.Hash(history) == "e3cf0e0ddf56df30286dbaf39e64c47e29f979bc7c0e51c91f0afc2dd64631f9", "audited inputs");
        BetaCatalog.Require(ManifestContract.ValidatePublication(baseline, "beta") == "", "unsigned bootstrap");
        var doc = JsonNode.Parse(baseline)!.AsObject();
        var patcher = doc["patcher"]!.AsObject();
        BetaCatalog.Require(patcher["sha256"]!.GetValue<string>() == "fbf6de5402dab6b4df5b7502a8d342c61f5ec6fa6578d2d5ab6eefaedee4641e" &&
            JsonNode.DeepEquals(doc["translation"]!["files"], JsonNode.Parse(history)!["files"]), "audited assets");

        using var root = RSA.Create(3072);
        using var spare = RSA.Create(3072);
        var pin = BetaCatalog.KeyId(root);
        var publicPem = root.ExportSubjectPublicKeyInfoPem();
        var security = doc["security"]!.AsObject();
        security["signatureUrl"] = "https://raw.githubusercontent.com/Skileton95/IceAndFlame-Updates/main/manifest-beta.json.sig";
        security["publicKeyId"] = pin;
        BetaCatalog.Require(!security["signatureRequired"]!.GetValue<bool>(), "compatibility flag");

        // Synthetic next translation; the two audited PAK assets become historical.
        var translation = doc["translation"]!.AsObject();
        translation["version"] = "4.3.12";
        translation["releaseNotes"] = "Laboratory fixture";
        var sizes = new Dictionary<string, long> { [BetaCatalog.Executable] = 82270498 };
        foreach (var file in translation["files"]!.AsArray())
        {
            var name = file!["name"]!.GetValue<string>();
            var sample = Encoding.UTF8.GetBytes("LAB/" + name);
            file["sha256"] = BetaCatalog.Hash(sample);
            file["url"] = $"https://github.com/Skileton95/IceAndFlame-Updates/releases/download/translation-beta-4.3.12/{name[1..]}";
            sizes.Add(name, sample.Length);
        }
        byte[] Sign(byte[] bytes) => root.SignData(bytes, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        var manifest = JsonSerializer.SerializeToUtf8Bytes(doc);
        var proof = Sign(manifest);
        BetaCatalog.Require(ManifestContract.ValidatePublication(manifest, "beta") == pin &&
            root.VerifyData(manifest, proof, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1), "legacy pair");
        var now = DateTimeOffset.UtcNow;
        string Stamp(DateTimeOffset t) => t.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", System.Globalization.CultureInfo.InvariantCulture);
        var payload = JsonSerializer.SerializeToUtf8Bytes(new
        {
            format = 1, role = BetaCatalog.Role, channel = "beta", keyId = pin, sequence = 1L,
            issuedUtc = Stamp(now), expiresUtc = Stamp(now.AddDays(7)), manifest, manifestSignature = proof, sizes,
            history = new[] { new {
                version = "4.3.11", tag = "translation-4.3.11", sha256 = BetaCatalog.Hash(history),
                length = history.Length, metadata = history, sizes = new Dictionary<string, long>
                { ["~RU_PATCH_1_P.pak"] = 85681437, ["~RU_QFONT.pak"] = 176201625 }
            } }
        });
        var envelope = JsonSerializer.SerializeToUtf8Bytes(new { payload, signature = Sign(BetaCatalog.SigningInput(payload)) });
        var verified = BetaCatalog.Open(envelope, publicPem, pin);
        verified.RequireFresh(now);
        BetaCatalog.Require(verified.Manifest.SequenceEqual(manifest) && verified.Releases.Count == 2 &&
            verified.Releases[1].Metadata.SequenceEqual(history), "signed history");
        foreach (var key in new[] { spare.ExportSubjectPublicKeyInfoPem(), "placeholder", "" })
        {
            try { BetaCatalog.Open(envelope, key, pin); }
            catch (InvalidDataException) { continue; }
            throw new InvalidDataException("A substitute key was accepted.");
        }
        Console.WriteLine("PASS Beta catalog: pinned inputs, compatibility pair, signed envelope, history, untrusted roots rejected.");
    }
}
