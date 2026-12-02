using System.Net;
using System.Net.Http;

namespace Osmium.Core.Network;

public sealed class LocalProxyPolicy : IWebProxy
{
    public static readonly LocalProxyPolicy Instance = new();

    public static volatile bool Bypass = true;

    public ICredentials? Credentials
    {
        get => HttpClient.DefaultProxy.Credentials;
        set => HttpClient.DefaultProxy.Credentials = value;
    }

    public Uri? GetProxy(Uri destination) => HttpClient.DefaultProxy.GetProxy(destination);

    public bool IsBypassed(Uri host) => Bypass || HttpClient.DefaultProxy.IsBypassed(host);
}