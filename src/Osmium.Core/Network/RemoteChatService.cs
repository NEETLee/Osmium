using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public enum RemoteChatConnectionState
{
    Idle = 0,
    Connecting = 1,
    Connected = 2,
    Failed = 3,
    PeerDisabled = 4,
    Unsupported = 5
}

public enum ChatMessageKind : byte
{
    Text = 1,
    Voice = 2,
    Image = 3,
    Video = 4,
    File = 5,
    SystemNotice = 6
}

public enum ChatMessageTransferState
{
    Sending,
    Receiving,
    Completed,
    Delivered,
    Failed,
    Canceled
}

public sealed class EphemeralChatMessage
{
    public required Guid Id { get; init; }
    public required bool IsOutgoing { get; init; }
    public required ChatMessageKind Kind { get; init; }
    public required DateTimeOffset TimestampUtc { get; init; }
    public string SenderName { get; init; } = string.Empty;
    public string Text { get; set; } = string.Empty;
    public string FileName { get; set; } = string.Empty;
    public string MimeType { get; set; } = string.Empty;
    public long TotalBytes { get; set; }
    public long TransferredBytes { get; set; }
    public int DurationMs { get; set; }
    public byte[]? MemoryData { get; set; }
    public string? EphemeralFilePath { get; set; }
    public ChatMessageTransferState State { get; set; }
    public string? ErrorText { get; set; }

    public double ProgressFraction =>
        TotalBytes > 0 ? Math.Clamp((double)TransferredBytes / TotalBytes, 0.0, 1.0) : (State is ChatMessageTransferState.Completed or ChatMessageTransferState.Delivered ? 1.0 : 0.0);

    public void ScrubMemory()
    {
        if (MemoryData != null)
        {
            CryptographicOperations.ZeroMemory(MemoryData);
            MemoryData = null;
        }

        Text = string.Empty;
        EphemeralFilePath = null;
    }
}

public sealed class ChatWindowPopupEventArgs : EventArgs
{
    public required bool TriggeredByPeer { get; init; }
    public required string PeerName { get; init; }
    public required bool IsLocalHost { get; init; }
}

public sealed class RemoteChatService : IDisposable
{
    private const byte PacketTypePing = 0x12;
    private const byte PacketTypePong = 0x13;
    private const byte PacketTypeChatData = 0x44;

    private const byte FrameOpenWindowNotice = 1;
    private const byte FrameTextMessage = 2;
    private const byte FrameMediaStart = 3;
    private const byte FrameMediaChunk = 4;
    private const byte FrameMediaEnd = 5;
    private const byte FrameMediaCancel = 6;
    private const byte FrameDeliveryAck = 7;

    private const int ChunkPayloadSize = 16 * 1024;
    private const int MaxPacketBodyBytes = 64 * 1024;
    private const int MaxTextChars = 16_384;
    private const long MaxVoiceBytes = 4L * 1024 * 1024;
    private const long MaxImageBytes = 24L * 1024 * 1024;
    private const long MaxFileOrVideoBytes = 512L * 1024 * 1024;
    private const int MaxMessagesPerSession = 500;
    private const int MaxActiveIncomingMedia = 8;

    private static readonly Regex SafeExtensionRegex = new(@"^\.[a-zA-Z0-9]{1,8}$", RegexOptions.Compiled);
    private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
        { ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp" };
    private static readonly HashSet<string> VideoExtensions = new(StringComparer.OrdinalIgnoreCase)
        { ".mp4", ".mov", ".webm", ".mkv", ".avi", ".wmv", ".m4v" };

    private sealed class IncomingMediaState : IDisposable
    {
        public required EphemeralChatMessage Message { get; init; }
        public MemoryStream? MemoryBuffer { get; init; }
        public FileStream? FileStream { get; init; }
        public IncrementalHash Hasher { get; } = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        public uint NextChunkIndex { get; set; }
        public long ReceivedBytes { get; set; }

        public void Dispose()
        {
            Hasher.Dispose();
            MemoryBuffer?.Dispose();
            FileStream?.Dispose();
        }
    }

    private sealed class ActiveTransportLink
    {
        public required long Generation { get; init; }
        public required IntPtr Transport { get; init; }
        public required string LocalCandidatesJson { get; init; }
        public required CancellationTokenSource Cts { get; init; }
        public bool WaitingForAccept { get; set; }
        public bool PunchingStarted { get; set; }
        public bool Connected { get; set; }
        public int Route { get; set; }
        public string ActiveEndpoint { get; set; } = string.Empty;
        public Thread? ReceiveThread { get; set; }
        public Task? KeepaliveTask { get; set; }
        public Task? PunchTask { get; set; }
    }

    private readonly SettingsService _settings;
    private readonly SignalingClient _signaling;
    private readonly P2PCoordinator _coordinator;
    private readonly LoggingService _log;
    private readonly string _ephemeralRootDir;

    private readonly object _sync = new();
    private readonly object _sendLock = new();
    private readonly List<EphemeralChatMessage> _messages = [];
    private readonly Dictionary<Guid, EphemeralChatMessage> _messageById = new();
    private readonly ConcurrentDictionary<Guid, IncomingMediaState> _incomingMedia = new();
    private readonly ConcurrentDictionary<Guid, CancellationTokenSource> _outgoingCts = new();

    private RemoteChatSessionContext? _context;
    private ActiveTransportLink? _link;
    private string? _sessionTempDir;
    private long _generation;
    private RemoteChatConnectionState _connectionState = RemoteChatConnectionState.Idle;
    private string _statusDetail = string.Empty;
    private int _connectedRoute;
    private bool _disposed;

    public event Action<ChatWindowPopupEventArgs>? WindowPopupRequested;
    public event Action<RemoteChatConnectionState, int, string>? ConnectionStateChanged;
    public event Action<EphemeralChatMessage>? MessageAdded;
    public event Action<EphemeralChatMessage>? MessageUpdated;
    public event Action? SessionDestroyed;

    public RemoteChatService(
        SettingsService settings,
        SignalingClient signaling,
        P2PCoordinator coordinator,
        LoggingService log)
    {
        _settings = settings;
        _signaling = signaling;
        _coordinator = coordinator;
        _log = log;
        _ephemeralRootDir = Path.Combine(settings.DataDirectory, "EphemeralChat");

        SweepOrphanedEphemeralDirectories();

        _coordinator.RemoteChatContextChanged += OnRemoteChatContextChanged;
        _signaling.ChatSignalReceived += OnChatSignalReceived;
    }

    public bool IsSessionActive
    {
        get
        {
            lock (_sync) return _context != null;
        }
    }

    public bool IsChatSupportedByPeer
    {
        get
        {
            lock (_sync) return _context?.ChatSupported == true;
        }
    }

    public bool IsEnabledLocally => _settings.Settings.EnableRemoteChat;

    public bool CanOpenChat
    {
        get
        {
            lock (_sync) return _context != null && _context.ChatSupported && _settings.Settings.EnableRemoteChat;
        }
    }

    public RemoteChatConnectionState ConnectionState
    {
        get
        {
            lock (_sync) return _connectionState;
        }
    }

    public int ConnectedRoute
    {
        get
        {
            lock (_sync) return _connectedRoute;
        }
    }

    public string StatusDetail
    {
        get
        {
            lock (_sync) return _statusDetail;
        }
    }

    public string PeerName
    {
        get
        {
            lock (_sync) return _context?.PeerName ?? string.Empty;
        }
    }

    public bool IsLocalHost
    {
        get
        {
            lock (_sync) return _context?.IsHost == true;
        }
    }

    public IReadOnlyList<EphemeralChatMessage> GetMessagesSnapshot()
    {
        lock (_sync) return _messages.ToArray();
    }

    private void OnRemoteChatContextChanged(RemoteChatSessionContext? context)
    {
        if (context == null)
        {
            DestroyCurrentSession();
            return;
        }

        string? previousSessionId;
        lock (_sync)
        {
            previousSessionId = _context?.SessionId;
        }

        if (!string.IsNullOrEmpty(previousSessionId) &&
            !string.Equals(previousSessionId, context.SessionId, StringComparison.Ordinal))
        {
            DestroyCurrentSession();
        }

        lock (_sync)
        {
            _context = context;
            _connectionState = context.ChatSupported
                ? RemoteChatConnectionState.Idle
                : RemoteChatConnectionState.Unsupported;
            _statusDetail = string.Empty;
            _connectedRoute = 0;
        }

        ConnectionStateChanged?.Invoke(_connectionState, 0, string.Empty);
    }

    public Task<(bool Ok, string ReasonCode)> OpenChatAsync(bool forceReconnect = false)
    {
        RemoteChatSessionContext? ctx;
        ActiveTransportLink? existing;
        lock (_sync)
        {
            ctx = _context;
            existing = _link;
        }

        if (ctx == null)
        {
            return Task.FromResult((false, "NO_SESSION"));
        }

        if (!_settings.Settings.EnableRemoteChat)
        {
            return Task.FromResult((false, "LOCAL_DISABLED"));
        }

        if (!ctx.ChatSupported)
        {
            SetConnectionState(RemoteChatConnectionState.Unsupported, 0, "UNSUPPORTED_PLATFORM");
            return Task.FromResult((false, "UNSUPPORTED_PLATFORM"));
        }

        WindowPopupRequested?.Invoke(new ChatWindowPopupEventArgs
        {
            TriggeredByPeer = false,
            PeerName = ctx.PeerName,
            IsLocalHost = ctx.IsHost
        });

        if (!forceReconnect && existing != null)
        {
            if (existing.Connected)
            {
                SendRawChatFrame(existing.Transport, [FrameOpenWindowNotice]);
                return Task.FromResult((true, "OK"));
            }

            if (existing.WaitingForAccept || existing.PunchingStarted)
            {
                return Task.FromResult((true, "CONNECTING"));
            }
        }

        _ = Task.Run(() => InitiateLocalOpenAsync(ctx));
        return Task.FromResult((true, "CONNECTING"));
    }

    private async Task InitiateLocalOpenAsync(RemoteChatSessionContext ctx)
    {
        long gen;
        CancellationTokenSource cts;
        lock (_sync)
        {
            if (_disposed || _context == null || !string.Equals(_context.SessionId, ctx.SessionId, StringComparison.Ordinal))
            {
                return;
            }

            TearDownLinkLocked();
            gen = ++_generation;
            cts = new CancellationTokenSource();
            _connectionState = RemoteChatConnectionState.Connecting;
            _statusDetail = string.Empty;
            _connectedRoute = 0;
        }

        ConnectionStateChanged?.Invoke(RemoteChatConnectionState.Connecting, 0, string.Empty);

        var (transport, localCands) = await ProbeChatTransportAsync(ctx.StunHost, ctx.StunPort, cts.Token);
        if (transport == IntPtr.Zero)
        {
            cts.Dispose();
            if (IsCurrentGeneration(gen))
            {
                SetConnectionState(RemoteChatConnectionState.Failed, 0, "BIND_FAILED");
            }

            return;
        }

        var link = new ActiveTransportLink
        {
            Generation = gen,
            Transport = transport,
            LocalCandidatesJson = localCands,
            Cts = cts,
            WaitingForAccept = true
        };

        lock (_sync)
        {
            if (_disposed || _generation != gen || _context == null ||
                !string.Equals(_context.SessionId, ctx.SessionId, StringComparison.Ordinal))
            {
                NativeMethods.Osmium_DestroyTransport(transport);
                cts.Dispose();
                return;
            }

            _link = link;
        }

        bool sent = await _signaling.SendChatSignalAsync(ctx.SessionId, "open", localCands, ct: cts.Token);
        if (!sent)
        {
            if (IsCurrentGeneration(gen))
            {
                TearDownCurrentLink(RemoteChatConnectionState.Failed, "SIGNALING_OFFLINE");
            }

            return;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(15), cts.Token);
                bool timedOut = false;
                lock (_sync)
                {
                    if (_generation == gen && ReferenceEquals(_link, link) && link.WaitingForAccept && !link.PunchingStarted)
                    {
                        timedOut = true;
                    }
                }

                if (timedOut)
                {
                    TearDownCurrentLink(RemoteChatConnectionState.Failed, "ACCEPT_TIMEOUT");
                }
            }
            catch (OperationCanceledException)
            {
            }
        });
    }

    private void OnChatSignalReceived(ChatSignalEventArgs args)
    {
        _ = Task.Run(() => HandleChatSignalAsync(args));
    }

    private async Task HandleChatSignalAsync(ChatSignalEventArgs args)
    {
        RemoteChatSessionContext? ctx;
        lock (_sync)
        {
            ctx = _context;
        }

        if (ctx == null || !string.Equals(ctx.SessionId, args.SessionId, StringComparison.Ordinal))
        {
            return;
        }

        string action = args.Action.Trim().ToLowerInvariant();
        if (action == "reject")
        {
            var nextState = string.Equals(args.Reason, "PEER_DISABLED", StringComparison.OrdinalIgnoreCase)
                ? RemoteChatConnectionState.PeerDisabled
                : string.Equals(args.Reason, "UNSUPPORTED_PLATFORM", StringComparison.OrdinalIgnoreCase)
                    ? RemoteChatConnectionState.Unsupported
                    : RemoteChatConnectionState.Failed;
            TearDownCurrentLink(nextState, args.Reason);
            return;
        }

        if (action == "close")
        {
            return;
        }

        if (!ctx.ChatSupported)
        {
            await _signaling.SendChatSignalAsync(ctx.SessionId, "reject", reason: "UNSUPPORTED_PLATFORM");
            return;
        }

        if (action == "open")
        {
            if (!_settings.Settings.EnableRemoteChat)
            {
                await _signaling.SendChatSignalAsync(ctx.SessionId, "reject", reason: "PEER_DISABLED");
                return;
            }

            // Auto-popup chat window on the peer side when initiated from either Host or Controller.
            WindowPopupRequested?.Invoke(new ChatWindowPopupEventArgs
            {
                TriggeredByPeer = true,
                PeerName = ctx.PeerName,
                IsLocalHost = ctx.IsHost
            });

            ActiveTransportLink? existing;
            lock (_sync) existing = _link;

            if (existing != null && existing.Connected)
            {
                SendRawChatFrame(existing.Transport, [FrameOpenWindowNotice]);
                return;
            }

            // Glare resolution: if we already created a transport and sent 'open', reuse it directly.
            if (existing != null && existing.WaitingForAccept && !existing.PunchingStarted)
            {
                existing.WaitingForAccept = false;
                await _signaling.SendChatSignalAsync(ctx.SessionId, "accept", existing.LocalCandidatesJson, ct: existing.Cts.Token);
                BeginHolePunch(ctx, existing, args.CandidatesJson, args.SamePublicNetwork, args.PunchDelayMs);
                return;
            }

            long gen;
            CancellationTokenSource cts;
            lock (_sync)
            {
                if (_disposed || _context == null || !string.Equals(_context.SessionId, ctx.SessionId, StringComparison.Ordinal))
                {
                    return;
                }

                TearDownLinkLocked();
                gen = ++_generation;
                cts = new CancellationTokenSource();
                _connectionState = RemoteChatConnectionState.Connecting;
                _statusDetail = string.Empty;
                _connectedRoute = 0;
            }

            ConnectionStateChanged?.Invoke(RemoteChatConnectionState.Connecting, 0, string.Empty);

            string stunHost = !string.IsNullOrWhiteSpace(args.StunHost) ? args.StunHost : ctx.StunHost;
            ushort stunPort = args.StunPort > 0 ? args.StunPort : ctx.StunPort;
            var (transport, localCands) = await ProbeChatTransportAsync(stunHost, stunPort, cts.Token);
            if (transport == IntPtr.Zero)
            {
                cts.Dispose();
                if (IsCurrentGeneration(gen))
                {
                    SetConnectionState(RemoteChatConnectionState.Failed, 0, "BIND_FAILED");
                }

                return;
            }

            var link = new ActiveTransportLink
            {
                Generation = gen,
                Transport = transport,
                LocalCandidatesJson = localCands,
                Cts = cts,
                WaitingForAccept = false
            };

            lock (_sync)
            {
                if (_disposed || _generation != gen || _context == null ||
                    !string.Equals(_context.SessionId, ctx.SessionId, StringComparison.Ordinal))
                {
                    NativeMethods.Osmium_DestroyTransport(transport);
                    cts.Dispose();
                    return;
                }

                _link = link;
            }

            bool sent = await _signaling.SendChatSignalAsync(ctx.SessionId, "accept", localCands, ct: cts.Token);
            if (!sent)
            {
                if (IsCurrentGeneration(gen))
                {
                    TearDownCurrentLink(RemoteChatConnectionState.Failed, "SIGNALING_OFFLINE");
                }

                return;
            }

            BeginHolePunch(ctx, link, args.CandidatesJson, args.SamePublicNetwork, args.PunchDelayMs);
            return;
        }

        if (action == "accept")
        {
            ActiveTransportLink? link;
            lock (_sync) link = _link;
            if (link == null || link.PunchingStarted || link.Connected)
            {
                return;
            }

            link.WaitingForAccept = false;
            BeginHolePunch(ctx, link, args.CandidatesJson, args.SamePublicNetwork, args.PunchDelayMs);
        }
    }

    private void BeginHolePunch(
        RemoteChatSessionContext ctx,
        ActiveTransportLink link,
        string peerCandidatesJson,
        bool samePublicNetwork,
        int punchDelayMs)
    {
        lock (_sync)
        {
            if (_disposed || !ReferenceEquals(_link, link) || link.PunchingStarted)
            {
                return;
            }

            link.PunchingStarted = true;
        }

        byte[] tokenCopy = (byte[])ctx.ChatSessionToken16.Clone();
        byte[] aesKeyCopy = (byte[])ctx.ChatAesKey32.Clone();
        int localRole = ctx.IsHost ? 2 : 1;

        link.PunchTask = Task.Run(() =>
        {
            try
            {
                NativeMethods.Osmium_SetNatPunchConservative(_settings.Settings.ConservativeNatPunch ? 1 : 0);
                NativeMethods.Osmium_SetTransportPunchHint(
                    link.Transport,
                    Math.Clamp(punchDelayMs, 0, 300),
                    (samePublicNetwork || ctx.SamePublicNetwork) ? 1 : 0);

                var epSb = new StringBuilder(128);
                int ok = NativeMethods.Osmium_ConnectPeerP2P(
                    link.Transport,
                    tokenCopy,
                    localRole,
                    string.IsNullOrWhiteSpace(peerCandidatesJson) ? "[]" : peerCandidatesJson,
                    12_000,
                    out int route,
                    epSb,
                    epSb.Capacity);

                if (ok == 0 || link.Cts.IsCancellationRequested || !IsCurrentGeneration(link.Generation))
                {
                    if (IsCurrentGeneration(link.Generation))
                    {
                        TearDownCurrentLink(RemoteChatConnectionState.Failed, "PUNCH_FAILED");
                    }

                    return;
                }

                NativeMethods.Osmium_SetTransportEncryption(link.Transport, 1);
                if (NativeMethods.Osmium_SetTransportKey(link.Transport, aesKeyCopy) == 0)
                {
                    if (IsCurrentGeneration(link.Generation))
                    {
                        TearDownCurrentLink(RemoteChatConnectionState.Failed, "KEY_FAILED");
                    }

                    return;
                }

                NativeMethods.Osmium_SetTransportKcpEnabled(link.Transport, 1);

                lock (_sync)
                {
                    if (_disposed || !ReferenceEquals(_link, link) || link.Cts.IsCancellationRequested)
                    {
                        return;
                    }

                    link.Connected = true;
                    link.Route = route;
                    link.ActiveEndpoint = epSb.ToString();
                    _connectionState = RemoteChatConnectionState.Connected;
                    _connectedRoute = route;
                    _statusDetail = string.Empty;
                }

                _log.Info($"Remote chat dedicated P2P link established (route={route})");

                var rxThread = new Thread(() => ReceiveLoop(link))
                {
                    IsBackground = true,
                    Name = "OsmiumRemoteChatRx"
                };
                link.ReceiveThread = rxThread;
                rxThread.Start();

                link.KeepaliveTask = Task.Run(() => KeepaliveLoopAsync(link));
                ConnectionStateChanged?.Invoke(RemoteChatConnectionState.Connected, route, string.Empty);
            }
            catch (Exception ex)
            {
                _log.Warn($"Remote chat P2P punch failed: {ex.GetType().Name}");
                if (IsCurrentGeneration(link.Generation))
                {
                    TearDownCurrentLink(RemoteChatConnectionState.Failed, "PUNCH_FAILED");
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(tokenCopy);
                CryptographicOperations.ZeroMemory(aesKeyCopy);
            }
        });
    }

    private async Task<(IntPtr Handle, string CandidatesJson)> ProbeChatTransportAsync(
        string? stunHost,
        ushort stunPort,
        CancellationToken ct)
    {
        return await Task.Run(() =>
        {
            var sb = new StringBuilder(8192);
            IntPtr handle = IntPtr.Zero;
            if (!string.IsNullOrWhiteSpace(stunHost) && stunPort > 0)
            {
                int ok = NativeMethods.Osmium_CreateTransport(stunHost, stunPort, out handle, sb, sb.Capacity);
                if (ok != 0 && handle != IntPtr.Zero)
                {
                    return (handle, sb.Length > 0 ? sb.ToString() : "[]");
                }
            }

            sb.Clear();
            int localOk = NativeMethods.Osmium_CreateLocalTransport(out handle, sb, sb.Capacity);
            if (localOk != 0 && handle != IntPtr.Zero)
            {
                return (handle, sb.Length > 0 ? sb.ToString() : "[]");
            }

            return (IntPtr.Zero, "[]");
        }, ct);
    }

    private async Task KeepaliveLoopAsync(ActiveTransportLink link)
    {
        try
        {
            while (!link.Cts.IsCancellationRequested && link.Connected)
            {
                await Task.Delay(TimeSpan.FromSeconds(5), link.Cts.Token);
                if (link.Cts.IsCancellationRequested || !link.Connected) break;
                lock (_sendLock)
                {
                    if (link.Connected && !link.Cts.IsCancellationRequested)
                    {
                        NativeMethods.Osmium_TransportSendPacket(link.Transport, PacketTypePing, null, 0);
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch
        {
        }
    }

    private void ReceiveLoop(ActiveTransportLink link)
    {
        byte[] buffer = new byte[MaxPacketBodyBytes];
        try
        {
            while (!link.Cts.IsCancellationRequested)
            {
                int rc = NativeMethods.Osmium_TransportReceivePacket(
                    link.Transport,
                    out byte packetType,
                    buffer,
                    buffer.Length,
                    150,
                    out int payloadLen);

                if (rc == 0) continue;
                if (rc < 0)
                {
                    if (rc == -2) continue;
                    break;
                }

                if (packetType == PacketTypePing)
                {
                    lock (_sendLock)
                    {
                        if (link.Connected && !link.Cts.IsCancellationRequested)
                        {
                            NativeMethods.Osmium_TransportSendPacket(link.Transport, PacketTypePong, null, 0);
                        }
                    }

                    continue;
                }

                if (packetType == PacketTypePong) continue;

                if (packetType == PacketTypeChatData && payloadLen > 0 && payloadLen <= buffer.Length)
                {
                    HandleIncomingChatFrame(link, buffer.AsSpan(0, payloadLen));
                }
            }
        }
        catch
        {
        }
        finally
        {
            CryptographicOperations.ZeroMemory(buffer);
        }
    }

    private void HandleIncomingChatFrame(ActiveTransportLink link, ReadOnlySpan<byte> frame)
    {
        if (frame.Length < 1) return;
        byte kind = frame[0];

        RemoteChatSessionContext? ctx;
        lock (_sync) ctx = _context;
        if (ctx == null) return;

        switch (kind)
        {
            case FrameOpenWindowNotice:
            {
                if (_settings.Settings.EnableRemoteChat)
                {
                    WindowPopupRequested?.Invoke(new ChatWindowPopupEventArgs
                    {
                        TriggeredByPeer = true,
                        PeerName = ctx.PeerName,
                        IsLocalHost = ctx.IsHost
                    });
                }

                break;
            }
            case FrameTextMessage:
            {
                if (frame.Length < 1 + 16 + 8) return;
                var msgId = new Guid(frame.Slice(1, 16));
                long unixMs = BinaryPrimitives.ReadInt64LittleEndian(frame.Slice(17, 8));
                string text = Encoding.UTF8.GetString(frame[25..]);
                if (text.Length > MaxTextChars) text = text[..MaxTextChars];

                var msg = new EphemeralChatMessage
                {
                    Id = msgId,
                    IsOutgoing = false,
                    Kind = ChatMessageKind.Text,
                    TimestampUtc = SafeTimestamp(unixMs),
                    SenderName = ctx.PeerName,
                    Text = text,
                    State = ChatMessageTransferState.Completed
                };

                if (AddMessageIfNew(msg))
                {
                    SendDeliveryAck(link.Transport, msgId);
                    WakeWindowOnIncomingMessage(ctx);
                }

                break;
            }
            case FrameMediaStart:
            {
                HandleIncomingMediaStart(ctx, frame[1..]);
                break;
            }
            case FrameMediaChunk:
            {
                HandleIncomingMediaChunk(frame[1..]);
                break;
            }
            case FrameMediaEnd:
            {
                HandleIncomingMediaEnd(link, ctx, frame[1..]);
                break;
            }
            case FrameMediaCancel:
            {
                if (frame.Length < 1 + 16) return;
                var msgId = new Guid(frame.Slice(1, 16));
                if (_incomingMedia.TryRemove(msgId, out var state))
                {
                    string? pathToRemove = state.Message.EphemeralFilePath;
                    state.Dispose();
                    TryDeleteFileSilent(pathToRemove);
                    state.Message.EphemeralFilePath = null;
                    state.Message.State = ChatMessageTransferState.Canceled;
                    MessageUpdated?.Invoke(state.Message);
                }

                break;
            }
            case FrameDeliveryAck:
            {
                if (frame.Length < 1 + 16) return;
                var msgId = new Guid(frame.Slice(1, 16));
                EphemeralChatMessage? target = null;
                lock (_sync)
                {
                    if (_messageById.TryGetValue(msgId, out var m) && m.IsOutgoing)
                    {
                        m.State = ChatMessageTransferState.Delivered;
                        target = m;
                    }
                }

                if (target != null)
                {
                    MessageUpdated?.Invoke(target);
                }

                break;
            }
        }
    }

    private void HandleIncomingMediaStart(RemoteChatSessionContext ctx, ReadOnlySpan<byte> body)
    {
        if (body.Length < 16 + 8 + 1 + 4 + 8 + 2 + 2) return;
        if (_incomingMedia.Count >= MaxActiveIncomingMedia) return;

        int pos = 0;
        var msgId = new Guid(body.Slice(pos, 16));
        pos += 16;
        long unixMs = BinaryPrimitives.ReadInt64LittleEndian(body.Slice(pos, 8));
        pos += 8;
        var kind = (ChatMessageKind)body[pos++];
        int durationMs = BinaryPrimitives.ReadInt32LittleEndian(body.Slice(pos, 4));
        pos += 4;
        long totalBytes = BinaryPrimitives.ReadInt64LittleEndian(body.Slice(pos, 8));
        pos += 8;

        int nameLen = BinaryPrimitives.ReadUInt16LittleEndian(body.Slice(pos, 2));
        pos += 2;
        if (pos + nameLen + 2 > body.Length) return;
        string rawName = Encoding.UTF8.GetString(body.Slice(pos, nameLen));
        pos += nameLen;

        int mimeLen = BinaryPrimitives.ReadUInt16LittleEndian(body.Slice(pos, 2));
        pos += 2;
        if (pos + mimeLen > body.Length) return;
        string mime = Encoding.UTF8.GetString(body.Slice(pos, mimeLen));

        if (kind is not (ChatMessageKind.Voice or ChatMessageKind.Image or ChatMessageKind.Video or ChatMessageKind.File))
        {
            return;
        }

        long maxAllowed = kind switch
        {
            ChatMessageKind.Voice => MaxVoiceBytes,
            ChatMessageKind.Image => MaxImageBytes,
            _ => MaxFileOrVideoBytes
        };

        if (totalBytes <= 0 || totalBytes > maxAllowed) return;

        string safeDisplayName = SanitizeDisplayFileName(rawName, kind);
        bool keepInMemory = kind is ChatMessageKind.Voice or ChatMessageKind.Image;

        MemoryStream? mem = null;
        FileStream? fs = null;
        string? tempPath = null;
        try
        {
            if (keepInMemory)
            {
                mem = new MemoryStream((int)Math.Min(totalBytes, 1024 * 1024));
            }
            else
            {
                string dir = EnsureSessionTempDir();
                string safeExt = SanitizeExtension(Path.GetExtension(safeDisplayName));
                tempPath = Path.Combine(dir, $"{msgId:N}{safeExt}");
                fs = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 65536);
            }

            var msg = new EphemeralChatMessage
            {
                Id = msgId,
                IsOutgoing = false,
                Kind = kind,
                TimestampUtc = SafeTimestamp(unixMs),
                SenderName = ctx.PeerName,
                FileName = safeDisplayName,
                MimeType = mime.Length <= 128 ? mime : mime[..128],
                TotalBytes = totalBytes,
                TransferredBytes = 0,
                DurationMs = Math.Clamp(durationMs, 0, 120_000),
                EphemeralFilePath = tempPath,
                State = ChatMessageTransferState.Receiving
            };

            var state = new IncomingMediaState
            {
                Message = msg,
                MemoryBuffer = mem,
                FileStream = fs
            };

            if (!_incomingMedia.TryAdd(msgId, state))
            {
                state.Dispose();
                TryDeleteFileSilent(tempPath);
                return;
            }

            AddMessageIfNew(msg);
            WakeWindowOnIncomingMessage(ctx);
        }
        catch
        {
            mem?.Dispose();
            fs?.Dispose();
            TryDeleteFileSilent(tempPath);
        }
    }

    private void HandleIncomingMediaChunk(ReadOnlySpan<byte> body)
    {
        if (body.Length < 16 + 4) return;
        var msgId = new Guid(body[..16]);
        uint chunkIdx = BinaryPrimitives.ReadUInt32LittleEndian(body.Slice(16, 4));
        var data = body[20..];

        if (!_incomingMedia.TryGetValue(msgId, out var state)) return;
        if (chunkIdx != state.NextChunkIndex) return;
        if (state.ReceivedBytes + data.Length > state.Message.TotalBytes) return;

        try
        {
            if (state.MemoryBuffer != null)
            {
                state.MemoryBuffer.Write(data);
            }
            else if (state.FileStream != null)
            {
                state.FileStream.Write(data);
            }

            state.Hasher.AppendData(data);
            state.NextChunkIndex++;
            state.ReceivedBytes += data.Length;
            state.Message.TransferredBytes = state.ReceivedBytes;

            // Throttle progress UI refreshes for large files while keeping voice/images responsive.
            if (state.ReceivedBytes == state.Message.TotalBytes || (chunkIdx & 7) == 0)
            {
                MessageUpdated?.Invoke(state.Message);
            }
        }
        catch
        {
            if (_incomingMedia.TryRemove(msgId, out var removed))
            {
                string? p = removed.Message.EphemeralFilePath;
                removed.Dispose();
                TryDeleteFileSilent(p);
                removed.Message.EphemeralFilePath = null;
                removed.Message.State = ChatMessageTransferState.Failed;
                MessageUpdated?.Invoke(removed.Message);
            }
        }
    }

    private void HandleIncomingMediaEnd(ActiveTransportLink link, RemoteChatSessionContext ctx, ReadOnlySpan<byte> body)
    {
        if (body.Length < 16 + 32) return;
        var msgId = new Guid(body[..16]);
        var expectedHash = body.Slice(16, 32);

        if (!_incomingMedia.TryRemove(msgId, out var state)) return;

        bool valid = false;
        try
        {
            state.FileStream?.Flush();
            byte[] actualHash = state.Hasher.GetHashAndReset();
            valid = state.ReceivedBytes == state.Message.TotalBytes &&
                    CryptographicOperations.FixedTimeEquals(actualHash, expectedHash);

            if (valid && state.MemoryBuffer != null)
            {
                state.Message.MemoryData = state.MemoryBuffer.ToArray();
            }
        }
        catch
        {
            valid = false;
        }
        finally
        {
            state.Dispose();
        }

        if (valid)
        {
            state.Message.TransferredBytes = state.Message.TotalBytes;
            state.Message.State = ChatMessageTransferState.Completed;
            SendDeliveryAck(link.Transport, msgId);
            MessageUpdated?.Invoke(state.Message);
            WakeWindowOnIncomingMessage(ctx);
        }
        else
        {
            TryDeleteFileSilent(state.Message.EphemeralFilePath);
            state.Message.EphemeralFilePath = null;
            state.Message.ScrubMemory();
            state.Message.State = ChatMessageTransferState.Failed;
            MessageUpdated?.Invoke(state.Message);
        }
    }

    public async Task<bool> SendTextAsync(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return false;
        string trimmed = text.Trim();
        if (trimmed.Length > MaxTextChars) trimmed = trimmed[..MaxTextChars];

        ActiveTransportLink? link;
        lock (_sync) link = _link;
        if (link == null || !link.Connected) return false;

        var msgId = Guid.NewGuid();
        var now = DateTimeOffset.UtcNow;
        byte[] textBytes = Encoding.UTF8.GetBytes(trimmed);
        if (textBytes.Length > MaxPacketBodyBytes - 32) return false;

        byte[] frame = new byte[1 + 16 + 8 + textBytes.Length];
        frame[0] = FrameTextMessage;
        msgId.TryWriteBytes(frame.AsSpan(1, 16));
        BinaryPrimitives.WriteInt64LittleEndian(frame.AsSpan(17, 8), now.ToUnixTimeMilliseconds());
        textBytes.CopyTo(frame, 25);

        var msg = new EphemeralChatMessage
        {
            Id = msgId,
            IsOutgoing = true,
            Kind = ChatMessageKind.Text,
            TimestampUtc = now,
            Text = trimmed,
            State = ChatMessageTransferState.Sending
        };
        AddMessageIfNew(msg);

        bool sent = await SendFrameWithBackpressureAsync(link, frame, link.Cts.Token);
        msg.State = sent ? ChatMessageTransferState.Completed : ChatMessageTransferState.Failed;
        MessageUpdated?.Invoke(msg);
        return sent;
    }

    public async Task<bool> SendVoiceAsync(byte[] wavBytes, int durationMs)
    {
        if (wavBytes == null || wavBytes.Length < 44 || wavBytes.Length > MaxVoiceBytes) return false;

        ActiveTransportLink? link;
        lock (_sync) link = _link;
        if (link == null || !link.Connected) return false;

        byte[] localCopy = (byte[])wavBytes.Clone();
        var msg = new EphemeralChatMessage
        {
            Id = Guid.NewGuid(),
            IsOutgoing = true,
            Kind = ChatMessageKind.Voice,
            TimestampUtc = DateTimeOffset.UtcNow,
            FileName = "voice.wav",
            MimeType = "audio/wav",
            TotalBytes = localCopy.Length,
            TransferredBytes = 0,
            DurationMs = Math.Clamp(durationMs, 500, 60_000),
            MemoryData = localCopy,
            State = ChatMessageTransferState.Sending
        };

        AddMessageIfNew(msg);
        return await SendMemoryMediaAsync(link, msg, localCopy);
    }

    public async Task<bool> SendImageBytesAsync(byte[] imageBytes, string fileName, string mimeType)
    {
        if (imageBytes == null || imageBytes.Length == 0 || imageBytes.Length > MaxImageBytes) return false;

        ActiveTransportLink? link;
        lock (_sync) link = _link;
        if (link == null || !link.Connected) return false;

        byte[] localCopy = (byte[])imageBytes.Clone();
        var msg = new EphemeralChatMessage
        {
            Id = Guid.NewGuid(),
            IsOutgoing = true,
            Kind = ChatMessageKind.Image,
            TimestampUtc = DateTimeOffset.UtcNow,
            FileName = SanitizeDisplayFileName(fileName, ChatMessageKind.Image),
            MimeType = mimeType,
            TotalBytes = localCopy.Length,
            TransferredBytes = 0,
            MemoryData = localCopy,
            State = ChatMessageTransferState.Sending
        };

        AddMessageIfNew(msg);
        return await SendMemoryMediaAsync(link, msg, localCopy);
    }

    public async Task<(bool Ok, string? ErrorCode)> SendLocalFileAsync(string filePath, ChatMessageKind? forcedKind = null)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
        {
            return (false, "FILE_NOT_FOUND");
        }

        ActiveTransportLink? link;
        lock (_sync) link = _link;
        if (link == null || !link.Connected)
        {
            return (false, "NOT_CONNECTED");
        }

        var fi = new FileInfo(filePath);
        if (fi.Length <= 0)
        {
            return (false, "EMPTY_FILE");
        }

        string ext = fi.Extension;
        ChatMessageKind kind = forcedKind ?? ClassifyFileKind(ext, fi.Length);
        long maxAllowed = kind switch
        {
            ChatMessageKind.Image => MaxImageBytes,
            _ => MaxFileOrVideoBytes
        };

        if (fi.Length > maxAllowed)
        {
            return (false, "FILE_TOO_LARGE");
        }

        if (kind == ChatMessageKind.Image)
        {
            byte[] bytes = await File.ReadAllBytesAsync(filePath, link.Cts.Token);
            bool okImg = await SendImageBytesAsync(bytes, fi.Name, GuessMimeType(ext));
            CryptographicOperations.ZeroMemory(bytes);
            return (okImg, okImg ? null : "SEND_FAILED");
        }

        var msgId = Guid.NewGuid();
        var msg = new EphemeralChatMessage
        {
            Id = msgId,
            IsOutgoing = true,
            Kind = kind,
            TimestampUtc = DateTimeOffset.UtcNow,
            FileName = SanitizeDisplayFileName(fi.Name, kind),
            MimeType = GuessMimeType(ext),
            TotalBytes = fi.Length,
            TransferredBytes = 0,
            EphemeralFilePath = filePath,
            State = ChatMessageTransferState.Sending
        };
        AddMessageIfNew(msg);

        using var sendCts = CancellationTokenSource.CreateLinkedTokenSource(link.Cts.Token);
        _outgoingCts[msgId] = sendCts;
        try
        {
            byte[] startFrame = BuildMediaStartFrame(msg);
            if (!await SendFrameWithBackpressureAsync(link, startFrame, sendCts.Token))
            {
                msg.State = ChatMessageTransferState.Failed;
                MessageUpdated?.Invoke(msg);
                return (false, "SEND_FAILED");
            }

            using var hasher = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            await using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 65536, true);
            byte[] readBuf = new byte[ChunkPayloadSize];
            uint chunkIdx = 0;
            long sentTotal = 0;

            while (sentTotal < msg.TotalBytes)
            {
                sendCts.Token.ThrowIfCancellationRequested();
                int toRead = (int)Math.Min(readBuf.Length, msg.TotalBytes - sentTotal);
                int read = await fs.ReadAsync(readBuf.AsMemory(0, toRead), sendCts.Token);
                if (read <= 0) break;

                hasher.AppendData(readBuf, 0, read);
                byte[] chunkFrame = BuildMediaChunkFrame(msgId, chunkIdx, readBuf.AsSpan(0, read));
                if (!await SendFrameWithBackpressureAsync(link, chunkFrame, sendCts.Token))
                {
                    msg.State = ChatMessageTransferState.Failed;
                    MessageUpdated?.Invoke(msg);
                    return (false, "SEND_FAILED");
                }

                chunkIdx++;
                sentTotal += read;
                msg.TransferredBytes = sentTotal;
                if (sentTotal == msg.TotalBytes || (chunkIdx & 7) == 0)
                {
                    MessageUpdated?.Invoke(msg);
                }
            }

            if (sentTotal != msg.TotalBytes)
            {
                SendCancelFrame(link.Transport, msgId);
                msg.State = ChatMessageTransferState.Failed;
                MessageUpdated?.Invoke(msg);
                return (false, "READ_TRUNCATED");
            }

            byte[] hash = hasher.GetHashAndReset();
            byte[] endFrame = BuildMediaEndFrame(msgId, hash);
            bool endOk = await SendFrameWithBackpressureAsync(link, endFrame, sendCts.Token);
            msg.State = endOk ? ChatMessageTransferState.Completed : ChatMessageTransferState.Failed;
            MessageUpdated?.Invoke(msg);
            return (endOk, endOk ? null : "SEND_FAILED");
        }
        catch (OperationCanceledException)
        {
            SendCancelFrame(link.Transport, msgId);
            msg.State = ChatMessageTransferState.Canceled;
            MessageUpdated?.Invoke(msg);
            return (false, "CANCELED");
        }
        catch
        {
            SendCancelFrame(link.Transport, msgId);
            msg.State = ChatMessageTransferState.Failed;
            MessageUpdated?.Invoke(msg);
            return (false, "SEND_FAILED");
        }
        finally
        {
            _outgoingCts.TryRemove(msgId, out _);
        }
    }

    public void CancelOutgoingTransfer(Guid messageId)
    {
        if (_outgoingCts.TryGetValue(messageId, out var cts))
        {
            try
            {
                cts.Cancel();
            }
            catch
            {
            }
        }
    }

    private async Task<bool> SendMemoryMediaAsync(ActiveTransportLink link, EphemeralChatMessage msg, byte[] data)
    {
        using var sendCts = CancellationTokenSource.CreateLinkedTokenSource(link.Cts.Token);
        _outgoingCts[msg.Id] = sendCts;
        try
        {
            byte[] startFrame = BuildMediaStartFrame(msg);
            if (!await SendFrameWithBackpressureAsync(link, startFrame, sendCts.Token))
            {
                msg.State = ChatMessageTransferState.Failed;
                MessageUpdated?.Invoke(msg);
                return false;
            }

            using var hasher = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            int offset = 0;
            uint chunkIdx = 0;
            while (offset < data.Length)
            {
                sendCts.Token.ThrowIfCancellationRequested();
                int len = Math.Min(ChunkPayloadSize, data.Length - offset);
                hasher.AppendData(data, offset, len);

                byte[] chunkFrame = BuildMediaChunkFrame(msg.Id, chunkIdx, data.AsSpan(offset, len));
                if (!await SendFrameWithBackpressureAsync(link, chunkFrame, sendCts.Token))
                {
                    msg.State = ChatMessageTransferState.Failed;
                    MessageUpdated?.Invoke(msg);
                    return false;
                }

                chunkIdx++;
                offset += len;
                msg.TransferredBytes = offset;
                if (offset == data.Length || (chunkIdx & 7) == 0)
                {
                    MessageUpdated?.Invoke(msg);
                }
            }

            byte[] hash = hasher.GetHashAndReset();
            byte[] endFrame = BuildMediaEndFrame(msg.Id, hash);
            bool ok = await SendFrameWithBackpressureAsync(link, endFrame, sendCts.Token);
            msg.State = ok ? ChatMessageTransferState.Completed : ChatMessageTransferState.Failed;
            MessageUpdated?.Invoke(msg);
            return ok;
        }
        catch (OperationCanceledException)
        {
            SendCancelFrame(link.Transport, msg.Id);
            msg.State = ChatMessageTransferState.Canceled;
            MessageUpdated?.Invoke(msg);
            return false;
        }
        catch
        {
            SendCancelFrame(link.Transport, msg.Id);
            msg.State = ChatMessageTransferState.Failed;
            MessageUpdated?.Invoke(msg);
            return false;
        }
        finally
        {
            _outgoingCts.TryRemove(msg.Id, out _);
        }
    }

    private async Task<bool> SendFrameWithBackpressureAsync(ActiveTransportLink link, byte[] frame, CancellationToken ct)
    {
        int waitBudgetMs = 0;
        while (!ct.IsCancellationRequested && link.Connected)
        {
            int pending = NativeMethods.Osmium_TransportGetKcpWaitSnd(link.Transport);
            if (pending < 96) break;
            if (waitBudgetMs >= 15_000) return false;
            await Task.Delay(8, ct);
            waitBudgetMs += 8;
        }

        if (ct.IsCancellationRequested || !link.Connected) return false;
        return SendRawChatFrame(link.Transport, frame);
    }

    private bool SendRawChatFrame(IntPtr transport, byte[] frame)
    {
        if (transport == IntPtr.Zero || frame.Length == 0) return false;
        lock (_sendLock)
        {
            if (_link == null || _link.Transport != transport || !_link.Connected) return false;
            return NativeMethods.Osmium_TransportSendPacket(transport, PacketTypeChatData, frame, frame.Length) != 0;
        }
    }

    private void SendDeliveryAck(IntPtr transport, Guid msgId)
    {
        byte[] frame = new byte[1 + 16];
        frame[0] = FrameDeliveryAck;
        msgId.TryWriteBytes(frame.AsSpan(1, 16));
        SendRawChatFrame(transport, frame);
    }

    private void SendCancelFrame(IntPtr transport, Guid msgId)
    {
        byte[] frame = new byte[1 + 16];
        frame[0] = FrameMediaCancel;
        msgId.TryWriteBytes(frame.AsSpan(1, 16));
        SendRawChatFrame(transport, frame);
    }

    private static byte[] BuildMediaStartFrame(EphemeralChatMessage msg)
    {
        byte[] nameBytes = Encoding.UTF8.GetBytes(msg.FileName);
        if (nameBytes.Length > 512) nameBytes = nameBytes[..512];
        byte[] mimeBytes = Encoding.UTF8.GetBytes(msg.MimeType);
        if (mimeBytes.Length > 128) mimeBytes = mimeBytes[..128];

        byte[] frame = new byte[1 + 16 + 8 + 1 + 4 + 8 + 2 + nameBytes.Length + 2 + mimeBytes.Length];
        int pos = 0;
        frame[pos++] = FrameMediaStart;
        msg.Id.TryWriteBytes(frame.AsSpan(pos, 16));
        pos += 16;
        BinaryPrimitives.WriteInt64LittleEndian(frame.AsSpan(pos, 8), msg.TimestampUtc.ToUnixTimeMilliseconds());
        pos += 8;
        frame[pos++] = (byte)msg.Kind;
        BinaryPrimitives.WriteInt32LittleEndian(frame.AsSpan(pos, 4), msg.DurationMs);
        pos += 4;
        BinaryPrimitives.WriteInt64LittleEndian(frame.AsSpan(pos, 8), msg.TotalBytes);
        pos += 8;
        BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(pos, 2), (ushort)nameBytes.Length);
        pos += 2;
        nameBytes.CopyTo(frame, pos);
        pos += nameBytes.Length;
        BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(pos, 2), (ushort)mimeBytes.Length);
        pos += 2;
        mimeBytes.CopyTo(frame, pos);
        return frame;
    }

    private static byte[] BuildMediaChunkFrame(Guid msgId, uint chunkIdx, ReadOnlySpan<byte> data)
    {
        byte[] frame = new byte[1 + 16 + 4 + data.Length];
        frame[0] = FrameMediaChunk;
        msgId.TryWriteBytes(frame.AsSpan(1, 16));
        BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(17, 4), chunkIdx);
        data.CopyTo(frame.AsSpan(21));
        return frame;
    }

    private static byte[] BuildMediaEndFrame(Guid msgId, byte[] sha256)
    {
        byte[] frame = new byte[1 + 16 + 32];
        frame[0] = FrameMediaEnd;
        msgId.TryWriteBytes(frame.AsSpan(1, 16));
        sha256.AsSpan(0, 32).CopyTo(frame.AsSpan(17, 32));
        return frame;
    }

    private bool AddMessageIfNew(EphemeralChatMessage msg)
    {
        EphemeralChatMessage? evicted = null;
        lock (_sync)
        {
            if (!_messageById.TryAdd(msg.Id, msg)) return false;
            _messages.Add(msg);
            if (_messages.Count > MaxMessagesPerSession)
            {
                evicted = _messages[0];
                _messages.RemoveAt(0);
                _messageById.Remove(evicted.Id);
            }
        }

        if (evicted != null)
        {
            string? oldFile = !evicted.IsOutgoing ? evicted.EphemeralFilePath : null;
            evicted.ScrubMemory();
            TryDeleteFileSilent(oldFile);
        }

        MessageAdded?.Invoke(msg);
        return true;
    }

    private void WakeWindowOnIncomingMessage(RemoteChatSessionContext ctx)
    {
        if (_settings.Settings.EnableRemoteChat)
        {
            WindowPopupRequested?.Invoke(new ChatWindowPopupEventArgs
            {
                TriggeredByPeer = true,
                PeerName = ctx.PeerName,
                IsLocalHost = ctx.IsHost
            });
        }
    }

    private bool IsCurrentGeneration(long gen)
    {
        lock (_sync) return !_disposed && _generation == gen;
    }

    private void SetConnectionState(RemoteChatConnectionState state, int route, string detail)
    {
        lock (_sync)
        {
            _connectionState = state;
            _connectedRoute = route;
            _statusDetail = detail;
        }

        ConnectionStateChanged?.Invoke(state, route, detail);
    }

    private void TearDownCurrentLink(RemoteChatConnectionState nextState, string detail)
    {
        ActiveTransportLink? oldLink;
        lock (_sync)
        {
            _generation++;
            oldLink = _link;
            _link = null;
            _connectionState = nextState;
            _connectedRoute = 0;
            _statusDetail = detail;
        }

        DestroyTransportLinkAsync(oldLink);
        ConnectionStateChanged?.Invoke(nextState, 0, detail);
    }

    private void TearDownLinkLocked()
    {
        var oldLink = _link;
        _link = null;
        if (oldLink != null)
        {
            DestroyTransportLinkAsync(oldLink);
        }
    }

    private static void DestroyTransportLinkAsync(ActiveTransportLink? link)
    {
        if (link == null) return;
        link.Connected = false;
        try
        {
            link.Cts.Cancel();
        }
        catch
        {
        }

        try
        {
            NativeMethods.Osmium_CloseTransport(link.Transport);
        }
        catch
        {
        }

        _ = Task.Run(() =>
        {
            try
            {
                if (link.PunchTask != null && !link.PunchTask.IsCompleted)
                {
                    link.PunchTask.Wait(1500);
                }

                if (link.ReceiveThread != null && link.ReceiveThread.IsAlive &&
                    link.ReceiveThread != Thread.CurrentThread)
                {
                    link.ReceiveThread.Join(1500);
                }
            }
            catch
            {
            }
            finally
            {
                try
                {
                    NativeMethods.Osmium_DestroyTransport(link.Transport);
                }
                catch
                {
                }

                try
                {
                    link.Cts.Dispose();
                }
                catch
                {
                }
            }
        });
    }

    /// <summary>
    /// Immediately destroys all ephemeral chat messages, in-memory media buffers, active transfers,
    /// P2P transport, and session temporary files when a remote session ends.
    /// </summary>
    public void DestroyCurrentSession()
    {
        ActiveTransportLink? oldLink;
        string? tempDirToDelete;
        List<EphemeralChatMessage> toScrub;

        lock (_sync)
        {
            _generation++;
            _context = null;
            oldLink = _link;
            _link = null;
            tempDirToDelete = _sessionTempDir;
            _sessionTempDir = null;
            _connectionState = RemoteChatConnectionState.Idle;
            _connectedRoute = 0;
            _statusDetail = string.Empty;

            toScrub = new List<EphemeralChatMessage>(_messages);
            _messages.Clear();
            _messageById.Clear();
        }

        foreach (var kv in _outgoingCts)
        {
            try
            {
                kv.Value.Cancel();
            }
            catch
            {
            }
        }

        _outgoingCts.Clear();

        foreach (var kv in _incomingMedia)
        {
            if (_incomingMedia.TryRemove(kv.Key, out var state))
            {
                state.Dispose();
            }
        }

        // Notify UI FIRST so active chat window closes & releases any MediaPlayer/audio handles.
        try
        {
            SessionDestroyed?.Invoke();
        }
        catch
        {
        }

        DestroyTransportLinkAsync(oldLink);

        foreach (var m in toScrub)
        {
            m.ScrubMemory();
        }

        if (!string.IsNullOrWhiteSpace(tempDirToDelete))
        {
            DeleteDirectoryWithRetry(tempDirToDelete);
        }

        ConnectionStateChanged?.Invoke(RemoteChatConnectionState.Idle, 0, string.Empty);
    }

    private string EnsureSessionTempDir()
    {
        lock (_sync)
        {
            if (!string.IsNullOrWhiteSpace(_sessionTempDir) && Directory.Exists(_sessionTempDir))
            {
                return _sessionTempDir;
            }

            string dir = Path.Combine(_ephemeralRootDir, Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dir);
            _sessionTempDir = dir;
            return dir;
        }
    }

    private void SweepOrphanedEphemeralDirectories()
    {
        try
        {
            if (Directory.Exists(_ephemeralRootDir))
            {
                Directory.Delete(_ephemeralRootDir, recursive: true);
            }
        }
        catch
        {
        }
    }

    private static void DeleteDirectoryWithRetry(string path)
    {
        _ = Task.Run(async () =>
        {
            for (int i = 0; i < 12; i++)
            {
                try
                {
                    if (!Directory.Exists(path)) return;
                    Directory.Delete(path, recursive: true);
                    return;
                }
                catch
                {
                    await Task.Delay(75);
                }
            }
        });
    }

    private static void TryDeleteFileSilent(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return;
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch
        {
        }
    }

    private static DateTimeOffset SafeTimestamp(long unixMs)
    {
        try
        {
            if (unixMs > 946684800000L && unixMs < 4102444800000L)
            {
                return DateTimeOffset.FromUnixTimeMilliseconds(unixMs);
            }
        }
        catch
        {
        }

        return DateTimeOffset.UtcNow;
    }

    public static ChatMessageKind ClassifyFileKind(string extension, long fileSizeBytes)
    {
        if (VideoExtensions.Contains(extension)) return ChatMessageKind.Video;
        if (ImageExtensions.Contains(extension) && fileSizeBytes <= MaxImageBytes) return ChatMessageKind.Image;
        return ChatMessageKind.File;
    }

    private static string SanitizeDisplayFileName(string raw, ChatMessageKind kind)
    {
        string baseName = Path.GetFileName((raw ?? string.Empty).Trim());
        var sb = new StringBuilder(baseName.Length);
        char[] invalid = Path.GetInvalidFileNameChars();
        foreach (char c in baseName)
        {
            if (c < 0x20 || c == 0x7F || Array.IndexOf(invalid, c) >= 0) continue;
            sb.Append(c);
            if (sb.Length >= 180) break;
        }

        string cleaned = sb.ToString().Trim('.', ' ');
        if (!string.IsNullOrWhiteSpace(cleaned)) return cleaned;
        return kind switch
        {
            ChatMessageKind.Voice => "voice.wav",
            ChatMessageKind.Image => "image.png",
            ChatMessageKind.Video => "video.mp4",
            _ => "file.bin"
        };
    }

    private static string SanitizeExtension(string? ext)
    {
        if (string.IsNullOrWhiteSpace(ext)) return ".bin";
        string trimmed = ext.Trim();
        return SafeExtensionRegex.IsMatch(trimmed) ? trimmed.ToLowerInvariant() : ".bin";
    }

    private static string GuessMimeType(string ext) => (ext ?? string.Empty).ToLowerInvariant() switch
    {
        ".png" => "image/png",
        ".jpg" or ".jpeg" => "image/jpeg",
        ".webp" => "image/webp",
        ".gif" => "image/gif",
        ".bmp" => "image/bmp",
        ".mp4" or ".m4v" => "video/mp4",
        ".mov" => "video/quicktime",
        ".webm" => "video/webm",
        ".mkv" => "video/x-matroska",
        ".avi" => "video/x-msvideo",
        ".wmv" => "video/x-ms-wmv",
        ".wav" => "audio/wav",
        _ => "application/octet-stream"
    };

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
        }

        _coordinator.RemoteChatContextChanged -= OnRemoteChatContextChanged;
        _signaling.ChatSignalReceived -= OnChatSignalReceived;
        DestroyCurrentSession();
        SweepOrphanedEphemeralDirectories();
    }
}
