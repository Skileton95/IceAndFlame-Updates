#nullable enable
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace IceAndFlame;

// Wire contract shared by the offline lab producer and the Beta client.
// The caller supplies the public root, never the network or the envelope.
internal sealed class BetaCatalog
{
    internal const int MaxBytes = 2 * 1024 * 1024;
    internal const string Executable = "WOJDPatcher-Beta.exe";
    internal const string Role = "wojd-beta-catalog";
    internal static readonly TimeSpan ClockSkew = TimeSpan.FromMinutes(5);
    private static readonly byte[] Domain = Encoding.ASCII.GetBytes("WOJD/Beta/catalog/1\0");
    internal sealed record Release(string Version, string Tag, byte[] Metadata,
        IReadOnlyDictionary<string, long> Sizes);

    internal required long Sequence { get; init; }
    internal required DateTimeOffset Issued { get; init; }
    internal required DateTimeOffset Expires { get; init; }
    internal required string Digest { get; init; }
    internal required long ExeSize { get; init; }
    internal required byte[] Manifest { get; init; }
    internal required IReadOnlyList<Release> Releases { get; init; }

    internal static string Hash(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
    internal static string KeyId(RSA key) => "rsa-sha256-" + Hash(Encoding.UTF8.GetBytes(key.ExportSubjectPublicKeyInfoPem()));
    internal static byte[] SigningInput(byte[] payload) => [.. Domain, .. payload];

    internal static void Require(bool ok, string field)
    {
        if (!ok) throw new InvalidDataException("[SEC-030] Invalid signed Beta catalog: " + field);
    }

    internal static RSA OpenKey(string publicPem, string pinnedId)
    {
        Require(publicPem.Length <= 8192 && Regex.IsMatch(publicPem,
            @"\A\s*-----BEGIN PUBLIC KEY-----\s*[A-Za-z0-9+/=\r\n\t ]+-----END PUBLIC KEY-----\s*\z"), "SPKI");
        var key = RSA.Create();
        try
        {
            key.ImportFromPem(publicPem);
            Require(key.KeySize >= 2048 && KeyId(key) == pinnedId, "pinned key");
            return key;
        }
        catch { key.Dispose(); throw; }
    }

    internal void RequireFresh(DateTimeOffset now)
    {
        Require(Issued <= now + ClockSkew && now < Expires, "time window");
    }

    private static JsonDocument Parse(byte[] bytes)
    {
        var document = JsonDocument.Parse(bytes, new JsonDocumentOptions { MaxDepth = 32 });
        try { CheckNames(document.RootElement); return document; }
        catch { document.Dispose(); throw; }
    }

    private static void CheckNames(JsonElement node)
    {
        if (node.ValueKind == JsonValueKind.Object)
        {
            var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var pair in node.EnumerateObject())
            {
                Require(names.Add(pair.Name), "duplicate field");
                CheckNames(pair.Value);
            }
        }
        else if (node.ValueKind == JsonValueKind.Array)
            foreach (var child in node.EnumerateArray()) CheckNames(child);
        else if (node.ValueKind == JsonValueKind.String) _ = node.GetString();
    }

    private static void Fields(JsonElement item, params string[] expected)
    {
        Require(item.EnumerateObject().Count() == expected.Length &&
            expected.All(name => item.TryGetProperty(name, out _)), "fields");
    }

    private static string Text(JsonElement item, string name) =>
        item.GetProperty(name).GetString() ?? throw new InvalidDataException("Null catalog value.");

    private static byte[] Bytes(JsonElement item, string name)
    {
        var value = Text(item, name);
        var bytes = Convert.FromBase64String(value);
        Require(bytes.Length > 0 && Convert.ToBase64String(bytes) == value, "base64");
        return bytes;
    }

    private static DateTimeOffset Timestamp(JsonElement item, string field) =>
        DateTimeOffset.ParseExact(Text(item, field), "yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal);

    private static long Size(JsonElement item, string name)
    {
        var size = item.GetProperty(name).GetInt64();
        Require(size is > 0 and <= 17179869184L, "asset size");
        return size;
    }

    internal static BetaCatalog Open(byte[] envelope, string publicPem, string pinnedId)
    {
        try
        {
            Require(envelope.Length is > 0 and <= MaxBytes, "envelope length");
            using var key = OpenKey(publicPem, pinnedId);
            using var wrapper = Parse(envelope);
            var outer = wrapper.RootElement;
            Fields(outer, "payload", "signature");
            var payload = Bytes(outer, "payload");
            var signature = Bytes(outer, "signature");
            Require(key.VerifyData(SigningInput(payload), signature, HashAlgorithmName.SHA256,
                RSASignaturePadding.Pkcs1), "signature");

            // No payload fields, asset URLs, timestamps or metadata are used before verification.
            using var body = Parse(payload);
            var root = body.RootElement;
            Fields(root, "format", "role", "channel", "keyId", "sequence", "issuedUtc", "expiresUtc",
                "manifest", "manifestSignature", "sizes", "history");
            Require(root.GetProperty("format").GetInt32() == 1 && Text(root, "role") == Role &&
                Text(root, "channel") == "beta" && Text(root, "keyId") == pinnedId, "identity");
            long sequence = root.GetProperty("sequence").GetInt64();
            var issued = Timestamp(root, "issuedUtc");
            var expires = Timestamp(root, "expiresUtc");
            Require(sequence > 0 && expires > issued && expires - issued <= TimeSpan.FromDays(30), "lifetime");

            var manifest = Bytes(root, "manifest");
            Require(key.VerifyData(manifest, Bytes(root, "manifestSignature"), HashAlgorithmName.SHA256,
                RSASignaturePadding.Pkcs1), "compatibility signature");
            Require(ManifestContract.ValidatePublication(manifest, "beta") == pinnedId, "compatibility key");
            using var source = Parse(manifest);
            var current = source.RootElement.GetProperty("translation");
            var sizes = root.GetProperty("sizes");
            Fields(sizes, Executable, "~RU_PATCH_1_P.pak", "~RU_QFONT.pak");
            var releases = new List<Release> { ReadRelease(current, sizes, Encoding.UTF8.GetBytes(current.GetRawText())) };
            var latest = Version.Parse(releases[0].Version);
            var versions = new HashSet<string>(StringComparer.Ordinal);
            var history = root.GetProperty("history");
            Require(history.GetArrayLength() <= 20, "history length");
            foreach (var entry in history.EnumerateArray())
            {
                Fields(entry, "version", "tag", "sha256", "length", "metadata", "sizes");
                var metadata = Bytes(entry, "metadata");
                Require(Size(entry, "length") == metadata.Length && Hash(metadata) == Text(entry, "sha256"), "metadata digest");
                using var historical = Parse(metadata);
                var historicalSizes = entry.GetProperty("sizes");
                Fields(historicalSizes, "~RU_PATCH_1_P.pak", "~RU_QFONT.pak");
                var release = ReadRelease(historical.RootElement, historicalSizes, metadata);
                Require(Text(entry, "version") == release.Version && Text(entry, "tag") == release.Tag &&
                    versions.Add(release.Version) && Version.Parse(release.Version) < latest, "history identity");
                // Reuse every validation rule for the translation, including exact package names and URL roles.
                using var stream = new MemoryStream();
                using (var writer = new Utf8JsonWriter(stream))
                {
                    writer.WriteStartObject();
                    foreach (var property in source.RootElement.EnumerateObject())
                    {
                        if (property.Name != "translation") property.WriteTo(writer);
                        else { writer.WritePropertyName("translation"); historical.RootElement.WriteTo(writer); }
                    }
                    writer.WriteEndObject();
                }
                Require(ManifestContract.ValidatePublication(stream.ToArray(), "beta") == pinnedId, "history contract");
                releases.Add(release);
            }
            return new BetaCatalog
            {
                Sequence = sequence, Issued = issued, Expires = expires, Digest = Hash(envelope),
                Manifest = manifest, ExeSize = Size(sizes, Executable), Releases = releases
            };
        }
        catch (Exception ex) when (ex is JsonException or CryptographicException or FormatException or
            InvalidOperationException or ArgumentException or KeyNotFoundException or OverflowException)
        {
            throw new InvalidDataException("[SEC-030] Invalid signed Beta catalog.", ex);
        }
    }

    private static Release ReadRelease(JsonElement translation, JsonElement sizes, byte[] metadata)
    {
        var version = Text(translation, "version");
        Require(Version.Parse(version).ToString(3) == version, "canonical translation version");
        var files = translation.GetProperty("files");
        Require(files.GetArrayLength() == 2, "complete translation");
        var tag = Text(files[0], "url").Contains("/translation-beta-", StringComparison.Ordinal)
            ? "translation-beta-" + version : "translation-" + version;
        return new Release(version, tag, metadata, new Dictionary<string, long>(StringComparer.Ordinal)
        {
            ["~RU_PATCH_1_P.pak"] = Size(sizes, "~RU_PATCH_1_P.pak"),
            ["~RU_QFONT.pak"] = Size(sizes, "~RU_QFONT.pak")
        });
    }
}
