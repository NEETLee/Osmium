using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.App.Services;

internal static class AnnouncementService
{
    private sealed record AnnouncementListData(
        [property: JsonPropertyName("announcements")]
        List<ServerAnnouncement>? Announcements);

    private sealed record AnnouncementApiResponse(
        [property: JsonPropertyName("ok")] bool Ok,
        [property: JsonPropertyName("data")] AnnouncementListData? Data);

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private static readonly HttpClient Client = new(new HttpClientHandler
    {
        AllowAutoRedirect = false,
        Proxy = LocalProxyPolicy.Instance
    })
    {
        Timeout = TimeSpan.FromSeconds(8),
        MaxResponseContentBufferSize = 256 * 1024
    };

    public static async Task<IReadOnlyList<ServerAnnouncement>> FetchActiveAsync(Uri endpoint, CancellationToken token)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, endpoint);
        req.Headers.TryAddWithoutValidation("X-Client-Version", AppVersionInfo.Current);
        using var response = await Client.SendAsync(req, token).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode) return [];

        var payload = await response.Content
            .ReadFromJsonAsync<AnnouncementApiResponse>(JsonOpts, token)
            .ConfigureAwait(false);
        if (payload is not { Ok: true, Data.Announcements: { Count: > 0 } list }) return [];
        return list.Where(a => !string.IsNullOrWhiteSpace(a.Id) && !string.IsNullOrWhiteSpace(a.Title)).ToList();
    }
}