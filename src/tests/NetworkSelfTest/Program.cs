using System.Net;
using System.Net.Sockets;
using Osmium.Core.Network;

var window = new RelaySendWindow();
int initial = window.Available;
Check(initial == 256 * 1024);
window.Sent(initial);
Check(window.Available == 0 && window.InFlight == initial);
Check(!window.Acknowledge(initial + 1, 100));
Check(window.Acknowledge(1024, 100));
Check(!window.Acknowledge(1024, 150));
Check(window.Available == 1024);
// Slow delivery (128KB in 1000ms -> ~64KB half-second BDP) clamps down to 64KB minimum.
Check(window.Acknowledge(initial / 2, 1100));
Check(window.Available == 0);
Check(window.Acknowledge(initial, 1200));
Check(window.Available == 64 * 1024 && window.InFlight == 0);
// High-bandwidth BGP burst (1MB delivered in 250ms -> scales up to 1MB ceiling).
window.Sent(1024 * 1024);
Check(window.Acknowledge(initial + 1024 * 1024, 1450));
Check(window.Available == 1024 * 1024 && window.InFlight == 0);

using var listener = new TcpListener(IPAddress.Loopback, 0);
listener.Start();
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
using var socket = await StaggeredTcpConnect.ConnectAsync(
    [IPAddress.Parse("127.0.0.2"), IPAddress.Loopback], ((IPEndPoint)listener.LocalEndpoint).Port,
    () => new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp), timeout.Token);
Check(((IPEndPoint)socket.RemoteEndPoint!).Address.Equals(IPAddress.Loopback));

var relayUri = new Uri("wss://relay.example.com/relay?sessionId=sess-1234&role=client&token=super-secret-token&flow=1");
var headers = new Dictionary<string, IEnumerable<string>>
{
    ["X-Request-Id"] = ["req-abc-999"]
};
var relayEx = new System.Net.WebSockets.WebSocketException(
    System.Net.WebSockets.WebSocketError.NotAWebSocket,
    $"Server returned 500 for {relayUri}");
string diag = RelayDiagnostics.FormatFailure(
    relayUri, 1, "connect", HttpStatusCode.InternalServerError, headers, relayEx);
Check(diag.Contains("node=wss://relay.example.com/relay", StringComparison.Ordinal));
Check(diag.Contains("session=sess-1234", StringComparison.Ordinal));
Check(diag.Contains("http=500", StringComparison.Ordinal));
Check(diag.Contains("reqId=X-Request-Id=req-abc-999", StringComparison.Ordinal));
Check(!diag.Contains("super-secret-token", StringComparison.Ordinal));

Console.WriteLine("Relay send window and connection fallback passed.");

static void Check(bool condition)
{
    if (!condition) throw new InvalidOperationException("Network self-test failed.");
}
