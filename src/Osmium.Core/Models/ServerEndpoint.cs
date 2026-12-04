using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Osmium.Core.Models;

/// <summary>The HTTP and WebSocket origins and the local profile owned by one instance.</summary>
public sealed record ServerEndpoint
{
    private const string SelectorFile = "server-origin.txt";
    public static ServerEndpoint Official { get; } = new(new Uri(OsmiumSettings.FixedSignalingServerUrl));

    public Uri HttpOrigin { get; }
    public string SignalingUrl { get; }
    public bool IsCustom => HttpOrigin != Official.HttpOrigin;

    private ServerEndpoint(Uri address)
    {
        bool secure = address.Scheme is "https" or "wss";
        var origin = new UriBuilder(secure ? "https" : "http", address.IdnHost,
            address.IsDefaultPort ? -1 : address.Port);
        HttpOrigin = origin.Uri;
        origin.Scheme = secure ? "wss" : "ws";
        SignalingUrl = origin.Uri.GetLeftPart(UriPartial.Authority);
    }

    public static bool TryParse(string? input, out ServerEndpoint endpoint)
    {
        endpoint = Official;
        string value = input?.Trim() ?? "";
        if (value.Length == 0) return true;
        if (value.Any(char.IsWhiteSpace) || value.IndexOfAny(['\\', '@', '?', '#', '%']) >= 0)
            return false;
        string address = value.Contains("://", StringComparison.Ordinal) ? value : "https://" + value;
        string authority = address[(address.IndexOf("://", StringComparison.Ordinal) + 3)..].TrimEnd('/');
        if (authority.Length == 0 || authority.Contains('/') || authority.EndsWith(':') ||
            !Uri.TryCreate(address, UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("http" or "https" or "ws" or "wss") ||
            uri.HostNameType is not (UriHostNameType.Dns or UriHostNameType.IPv4 or UriHostNameType.IPv6) ||
            uri.Port == 0 || uri.AbsolutePath != "/")
            return false;
        endpoint = new ServerEndpoint(uri);
        return true;
    }

    public static ServerEndpoint ReadSelection(string root)
    {
        string selector = Path.Combine(root, SelectorFile);
        if (!File.Exists(selector)) return ReadLegacySelection(root);
        string value = File.ReadAllText(selector);
        if (string.IsNullOrWhiteSpace(value) || !TryParse(value, out var endpoint))
            throw new InvalidDataException("Invalid Osmium server origin in " + selector);
        return endpoint;
    }

    private static ServerEndpoint ReadLegacySelection(string root)
    {
        string file = Path.Combine(root, "settings.json");
        if (!File.Exists(file)) return Official;
        using var doc = JsonDocument.Parse(File.ReadAllText(file));
        if (doc.RootElement.TryGetProperty("signalingServerOverride", out var value) &&
            !string.IsNullOrWhiteSpace(value.GetString()))
        {
            if (TryParse(value.GetString(), out var endpoint)) return endpoint;
            throw new InvalidDataException("Invalid signalingServerOverride in " + file);
        }
        return Official;
    }

    public string GetProfileDirectory(string root)
    {
        // A legacy custom override and its unscoped credentials have unknown provenance.
        // Keep that profile intact, including when the user later selects the official server.
        if (!IsCustom && ReadLegacySelection(root) == Official) return root;
        byte[] key = SHA256.HashData(Encoding.UTF8.GetBytes(HttpOrigin.AbsoluteUri));
        return Path.Combine(root, "instances", Convert.ToHexString(key).ToLowerInvariant());
    }

    public void WriteSelection(string root)
    {
        Directory.CreateDirectory(root);
        string selector = Path.Combine(root, SelectorFile);
        string temporary = selector + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(temporary, HttpOrigin.GetLeftPart(UriPartial.Authority));
            File.Move(temporary, selector, overwrite: true);
        }
        finally
        {
            File.Delete(temporary);
        }
    }
}
