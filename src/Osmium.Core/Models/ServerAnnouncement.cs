using System.Text.Json.Serialization;

namespace Osmium.Core.Models;

public sealed record ServerAnnouncement
{
    [JsonPropertyName("id")]
    public string Id
    {
        get;
        init;
    } = string.Empty;

    [JsonPropertyName("title")]
    public string Title
    {
        get;
        init;
    } = string.Empty;

    [JsonPropertyName("content")]
    public string Content
    {
        get;
        init;
    } = string.Empty;

    [JsonPropertyName("important")]
    public bool Important
    {
        get;
        init;
    }

    [JsonPropertyName("closeDelaySec")]
    public int CloseDelaySec
    {
        get;
        init;
    }

    [JsonPropertyName("createdAt")]
    public long CreatedAt
    {
        get;
        init;
    }

    [JsonPropertyName("updatedAt")]
    public long UpdatedAt
    {
        get;
        init;
    }
}