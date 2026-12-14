#nullable enable
using System;
using System.IO;
using System.Text.Json.Nodes;

namespace IceAndFlame
{
    // Both documents must already have passed the schema and channel checks.
    // Unknown properties are protected by default, including nested extensions.
    public static class BetaChanges
    {
        private static void Strip(JsonObject obj, params string[] names)
        {
            foreach (var name in names) obj.Remove(name);
        }

        private static void Mask(JsonObject root, string role, bool bootstrap)
        {
            if (role == "patcher")
            {
                Strip(root, "sourceCommit");
                Strip(root["patcher"]!.AsObject(), "version", "url", "urls", "sha256", "releaseNotes",
                    "rolloutPercent", "mandatory", "blockedVersions");
                if (bootstrap) Strip(root["security"]!.AsObject(), "signatureUrl", "publicKeyId");
            }
            else
            {
                var translation = root["translation"]!.AsObject();
                Strip(translation, "version", "minPatcherVersion", "releaseNotes");
                Strip(translation["game"]!.AsObject(), "minBuild", "maxBuild", "blockUnknownBuild");
                foreach (var file in translation["files"]!.AsArray())
                    Strip(file!.AsObject(), "url", "urls", "sha256");
            }
        }

        public static void Check(byte[] original, byte[] candidate, string role)
        {
            if (role != "patcher" && role != "translation") throw new InvalidDataException("Unknown publication role.");
            var before = JsonNode.Parse(original)!.AsObject();
            var after = JsonNode.Parse(candidate)!.AsObject();
            bool bootstrap = before["security"]!["publicKeyId"]!.GetValue<string>().Length == 0;
            if ((bootstrap && role != "patcher") || after["security"]!["publicKeyId"]!.GetValue<string>().Length == 0)
                throw new InvalidDataException("Signed Beta base and candidate required.");
            if (Version.Parse(after[role]!["version"]!.GetValue<string>()) <=
                Version.Parse(before[role]!["version"]!.GetValue<string>()))
                throw new InvalidDataException("A new version is required.");
            Mask(before, role, bootstrap);
            Mask(after, role, bootstrap);
            if (!JsonNode.DeepEquals(before, after))
                throw new InvalidDataException("Protected Beta fields changed.");
        }
    }
}
