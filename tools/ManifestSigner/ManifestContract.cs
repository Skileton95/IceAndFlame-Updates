#nullable enable
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace IceAndFlame
{
    // One source file for the application, the command-line validator and the
    // pinned PowerShell publisher. The caller supplies the channel independently.
    public static class ManifestContract
    {
        private const string Releases = "https://github.com/Skileton95/IceAndFlame-Updates/releases/download/";
        private const string Raw = "https://raw.githubusercontent.com/Skileton95/IceAndFlame-Updates/main/";
        private static readonly string[] Packages = { "~RU_PATCH_1_P.pak", "~RU_QFONT.pak" };

        // Historical installations can lack the leading tilde. No other
        // prefix, whitespace normalization or generic language marker is safe.
        public static bool OwnsPackage(string? name) =>
            Packages.Any(p => string.Equals(name, p, StringComparison.OrdinalIgnoreCase) ||
                              string.Equals(name, p.Substring(1), StringComparison.OrdinalIgnoreCase));

        private static void Require(bool ok, string field)
        {
            if (!ok) throw new InvalidDataException("[UPD-002] Invalid manifest field: " + field);
        }

        private static void CheckNames(JsonElement node)
        {
            if (node.ValueKind == JsonValueKind.Object)
            {
                var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (var item in node.EnumerateObject())
                {
                    Require(seen.Add(item.Name), "duplicate property");
                    CheckNames(item.Value);
                }
            }
            else if (node.ValueKind == JsonValueKind.Array)
                foreach (var item in node.EnumerateArray()) CheckNames(item);
            else if (node.ValueKind == JsonValueKind.String)
                _ = node.GetString(); // Also reject unpaired JSON surrogate escapes.
        }

        private static JsonElement Field(JsonElement obj, string name, JsonValueKind kind)
        {
            Require(obj.TryGetProperty(name, out var item) && item.ValueKind == kind, name);
            return item;
        }

        private static string Text(JsonElement obj, string name) =>
            Field(obj, name, JsonValueKind.String).GetString()!;

        private static bool Flag(JsonElement obj, string name)
        {
            Require(obj.TryGetProperty(name, out var item) &&
                item.ValueKind is JsonValueKind.True or JsonValueKind.False, name);
            return item.GetBoolean();
        }

        private static IEnumerable<string> Strings(JsonElement obj, string name)
        {
            // These optional fields are bound case-insensitively by the client.
            // CheckNames already rejected ambiguous variants of the same key.
            var list = obj.EnumerateObject().FirstOrDefault(p =>
                string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase)).Value;
            if (list.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null) yield break;
            Require(list.ValueKind == JsonValueKind.Array, name);
            foreach (var value in list.EnumerateArray())
            {
                Require(value.ValueKind == JsonValueKind.String, name);
                yield return value.GetString()!;
            }
        }

        private static string VersionNumber(string value)
        {
            Require(value.All(c => char.IsAsciiDigit(c) || c == '.') && value.Count(c => c == '.') == 2 &&
                Version.TryParse(value, out _), "version");
            return value;
        }

        private static void Https(string value)
        {
            Require(!value.Any(c => char.IsWhiteSpace(c) || char.IsControl(c) || c == '\\') &&
                Uri.TryCreate(value, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttps &&
                uri.Host.Length > 0 && uri.UserInfo.Length == 0 && uri.Fragment.Length == 0 &&
                uri.IsWellFormedOriginalString(), "HTTPS URL");
        }

        private static void Asset(JsonElement item)
        {
            string hash = Text(item, "sha256");
            Require(hash.Length == 64 && hash.All(Uri.IsHexDigit), "sha256");
            foreach (var url in Strings(item, "urls")) Https(url);
        }

        // Legacy unsigned DTOs allow PascalCase and optional null lists. Check
        // the wire document before deserialization can supply section defaults.
        public static void ValidateLegacy(JsonElement root, int schema)
        {
            Require(root.ValueKind == JsonValueKind.Object, "root");
            CheckNames(root);
            if (schema != 3) return;
            var properties = root.EnumerateObject().ToDictionary(p => p.Name, p => p.Value,
                StringComparer.OrdinalIgnoreCase);
            foreach (string key in new[] { "security", "support", "patcher", "translation" })
                Require(properties.TryGetValue(key, out var section) && section.ValueKind == JsonValueKind.Object, key);
            Require(properties.ContainsKey("channel"), "channel");
        }

        // An empty ID denotes a legacy unsigned document. Transitional signatures
        // still require a matching detached proof even if signatureRequired=false.
        public static string ValidatePublication(byte[] bytes, string channel)
        {
            try
            {
                using var doc = JsonDocument.Parse(bytes);
                var root = doc.RootElement;
                Require(root.ValueKind == JsonValueKind.Object, "root");
                CheckNames(root);
                Require(channel is "stable" or "beta" && Text(root, "channel") == channel, "channel");
                Require(Field(root, "schemaVersion", JsonValueKind.Number).TryGetInt32(out int schema) &&
                    schema == 3, "schemaVersion");
                bool beta = channel == "beta";
                var security = Field(root, "security", JsonValueKind.Object);
                bool required = Flag(security, "signatureRequired");
                string id = Text(security, "publicKeyId");
                string signature = Text(security, "signatureUrl");
                if (required || id.Length != 0 || signature.Length != 0)
                {
                    const string prefix = "rsa-sha256-";
                    Require(id.StartsWith(prefix, StringComparison.Ordinal) && id.Length == prefix.Length + 64 &&
                        id.Substring(prefix.Length).All(c => Uri.IsHexDigit(c) && !char.IsUpper(c)), "publicKeyId");
                    Require(signature == Raw + (beta ? "manifest-beta.json.sig" : "manifest.json.sig"), "signatureUrl");
                }

                var patcher = Field(root, "patcher", JsonValueKind.Object);
                string version = VersionNumber(Text(patcher, "version"));
                Asset(patcher);
                Require(Text(patcher, "url") == Releases + (beta ?
                    $"patcher-beta-{version}/WOJDPatcher-Beta.exe" : $"patcher-{version}/WOJDPatcher.exe"), "patcher.url");
                Flag(patcher, "mandatory");
                Text(patcher, "releaseNotes");
                Require(Field(patcher, "rolloutPercent", JsonValueKind.Number).TryGetInt32(out int percent)
                    && percent >= 0 && percent <= 100, "rolloutPercent");
                foreach (var blocked in Strings(patcher, "blockedVersions")) VersionNumber(blocked);

                var translation = Field(root, "translation", JsonValueKind.Object);
                string revision = VersionNumber(Text(translation, "version"));
                VersionNumber(Text(translation, "minPatcherVersion"));
                Text(translation, "releaseNotes");
                var game = Field(translation, "game", JsonValueKind.Object);
                Text(game, "minBuild");
                Text(game, "maxBuild");
                Flag(game, "blockUnknownBuild");

                var expected = new HashSet<string>(Packages, StringComparer.Ordinal);
                string? tag = null;
                foreach (var file in Field(translation, "files", JsonValueKind.Array).EnumerateArray())
                {
                    Require(file.ValueKind == JsonValueKind.Object, "translation.files");
                    string name = Text(file, "name");
                    Require(expected.Remove(name), "translation.files.name");
                    Asset(file);
                    string url = Text(file, "url");
                    // Beta can also carry a synchronized stable translation.
                    tag ??= beta && url.StartsWith(Releases + "translation-beta-", StringComparison.Ordinal)
                        ? "translation-beta-" : "translation-";
                    Require(url == Releases + tag + revision + "/" + name.Substring(1), "translation.files.url");
                }
                Require(expected.Count == 0, "translation.files");
                var support = Field(root, "support", JsonValueKind.Object);
                foreach (var key in new[] { "diagnosticsUploadUrl", "statusUrl" })
                {
                    string url = Text(support, key);
                    if (url.Length != 0) Https(url);
                }
                return id;
            }
            catch (Exception ex) when (ex is JsonException or InvalidOperationException or ArgumentException)
            {
                throw new InvalidDataException("[UPD-002] Invalid UTF-8 manifest.", ex);
            }
        }
    }
}
