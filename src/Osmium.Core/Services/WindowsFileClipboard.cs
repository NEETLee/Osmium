using System.Buffers.Binary;
using System.Runtime.InteropServices;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

internal sealed class WindowsFileClipboard : IDisposable
{
    internal const int MessageSize = 9;
    private const int RequestStartTimeoutMs = 12000;
    private const int VkControl = 0x11;
    private const int VkV = 0x56;
    private const uint WmQuit = 0x12;
    private const int ReplayMarker = 0x4F534D50;

    private enum MessageKind : byte { Offer = 1, Withdraw, Request, Unavailable }

    private sealed record Selection(uint Revision, uint Sequence, List<string> Paths);
    private sealed record Paste(uint RequestId, uint Sequence, IntPtr Window, IntPtr Focus, long StartedAt);

    private readonly AuxTransferChannel _channel;
    private readonly Func<long> _outgoingLimit;
    private readonly Action<uint> _clipboardWritten;
    private readonly Func<IntPtr, bool>? _isRemoteSessionWindow;
    private readonly HookProc _hookProc;
    private readonly object _gate = new();
    private Selection? _selection;
    private uint _revision;
    private uint _remoteRevision;
    private uint? _offerSequence;
    private Paste? _paste;
    private uint _nextRequest;
    private uint _lastServedRequest;
    private bool _sending;
    private bool _swallowV;
    private volatile bool _disposed;
    private volatile uint _hookThreadId;

    internal WindowsFileClipboard(AuxTransferChannel channel, Func<long> outgoingLimit, Action<uint> clipboardWritten,
        Func<IntPtr, bool>? isRemoteSessionWindow, LoggingService? log)
    {
        _channel = channel;
        _outgoingLimit = outgoingLimit;
        _clipboardWritten = clipboardWritten;
        _isRemoteSessionWindow = isRemoteSessionWindow;
        _hookProc = OnKeyboard;
        new Thread(() => RunKeyboardHook(log)) { IsBackground = true, Name = "OsmiumFilePaste" }.Start();
    }

    internal bool PublishSelection()
    {
        bool hasFiles = WindowsClipboardHelper.HasDropFiles();
        lock (_gate)
        {
            if (_disposed) return hasFiles;
            if (hasFiles && _outgoingLimit() > 0)
            {
                uint sequence = WindowsClipboardHelper.GetSequenceNumber();
                if (_selection?.Sequence == sequence) return true;
                if (!WindowsClipboardHelper.TryReadDropFiles(out var paths, out uint readSequence)) return true;
                if (!paths.Any(WindowsClipboardHelper.IsInsideStagingDir))
                {
                    // Reading a delayed CF_HDROP can advance the Windows clipboard sequence.
                    _selection = new Selection(++_revision, readSequence, paths);
                    Send(MessageKind.Offer, _revision);
                    return true;
                }
            }

            if (_selection != null)
            {
                _selection = null;
                Send(MessageKind.Withdraw, ++_revision);
            }
            return hasFiles;
        }
    }

    internal void HandleMessage(byte[] message)
    {
        if (message.Length != MessageSize) return;
        var kind = (MessageKind)message[0];
        uint revision = BinaryPrimitives.ReadUInt32LittleEndian(message.AsSpan(1));
        uint request = BinaryPrimitives.ReadUInt32LittleEndian(message.AsSpan(5));

        if (kind == MessageKind.Request && request != 0)
        {
            _ = ServeRequestAsync(revision, request);
            return;
        }

        lock (_gate)
        {
            if (_disposed) return;
            if (kind == MessageKind.Unavailable)
            {
                if (_paste?.RequestId == request) _paste = null;
                return;
            }
            if (kind is not (MessageKind.Offer or MessageKind.Withdraw) ||
                unchecked((int)(revision - _remoteRevision)) <= 0) return;

            _remoteRevision = revision;
            _paste = null;
            if (kind == MessageKind.Offer && CanReceiveFiles())
            {
                _offerSequence = WindowsClipboardHelper.SetFileOffer(_clipboardWritten);
            }
            else
            {
                ClearOffer();
            }
        }
    }

    private async Task ServeRequestAsync(uint revision, uint request)
    {
        Selection selection;
        long limit;
        lock (_gate)
        {
            if (_disposed || unchecked((int)(request - _lastServedRequest)) <= 0) return;
            _lastServedRequest = request;
            limit = _outgoingLimit();
            if (_selection is not { } current || current.Revision != revision || limit <= 0 ||
                current.Sequence != WindowsClipboardHelper.GetSequenceNumber() ||
                _sending || _channel.HasActiveOutgoingFileTransfer)
            {
                Send(MessageKind.Unavailable, revision, request);
                return;
            }
            selection = current;
            _sending = true;
        }

        try
        {
            if (!await _channel.StartSendFilesAsync(selection.Paths, limit, request, () => _outgoingLimit() >= limit))
                Send(MessageKind.Unavailable, revision, request);
        }
        finally
        {
            lock (_gate) _sending = false;
        }
    }

    internal bool IsExpectedRequest(uint request)
    {
        lock (_gate)
        {
            return !_disposed && _paste is { } paste && paste.RequestId == request &&
                   paste.Sequence == WindowsClipboardHelper.GetSequenceNumber();
        }
    }

    internal bool ReceiveFiles(IReadOnlyList<string> roots, uint request)
    {
        lock (_gate)
        {
            if (_disposed || !CanReceiveFiles()) return false;
            if (request == 0)
            {
                // Explicit file sends and older peers still deliver a normal file clipboard.
                _paste = null;
                _offerSequence = null;
                WindowsClipboardHelper.TrySetDropFiles(roots, _clipboardWritten);
                return false;
            }

            if (_paste is not { } paste || paste.RequestId != request) return false;
            _paste = null;
            uint stagedSequence = 0;
            if (!WindowsClipboardHelper.TrySetDropFiles(roots, sequence =>
                {
                    stagedSequence = sequence;
                    _clipboardWritten(sequence);
                }, paste.Sequence)) return false;

            _offerSequence = null;
            return GetForegroundWindow() == paste.Window && GetFocusedWindow(paste.Window) == paste.Focus &&
                   WindowsClipboardHelper.GetSequenceNumber() == stagedSequence && !HasOtherModifiers() &&
                   ReplayPaste();
        }
    }

    private bool CanReceiveFiles() =>
        _channel.ValidateIncomingTransfer?.Invoke(AuxTransferType.FileBatch, 0) == AuxTransferRejectReason.None;

    private bool TryBeginPaste()
    {
        IntPtr window = GetForegroundWindow();
        if (window == IntPtr.Zero || _isRemoteSessionWindow?.Invoke(window) == true ||
            !Monitor.TryEnter(_gate)) return false;
        try
        {
            if (_disposed || _offerSequence is not uint sequence ||
                sequence != WindowsClipboardHelper.GetSequenceNumber() || !CanReceiveFiles()) return false;
            long now = Environment.TickCount64;
            if (_paste is { } pending && (now - pending.StartedAt < RequestStartTimeoutMs ||
                _channel.HasIncomingFileRequest(pending.RequestId))) return true;

            _paste = new Paste(++_nextRequest, sequence, window, GetFocusedWindow(window), now);
            Paste paste = _paste;
            uint revision = _remoteRevision;
            _ = Task.Run(() => Send(MessageKind.Request, revision, paste.RequestId));
            return true;
        }
        finally
        {
            Monitor.Exit(_gate);
        }
    }

    private void Send(MessageKind kind, uint revision, uint request = 0)
    {
        var message = new byte[MessageSize];
        message[0] = (byte)kind;
        BinaryPrimitives.WriteUInt32LittleEndian(message.AsSpan(1), revision);
        BinaryPrimitives.WriteUInt32LittleEndian(message.AsSpan(5), request);
        _channel.SendFileClipboardMessage(message);
    }

    private void ClearOffer()
    {
        if (_offerSequence is uint sequence)
        {
            _offerSequence = null;
            WindowsClipboardHelper.ClearFileOffer(sequence, _clipboardWritten);
        }
    }

    public void Dispose()
    {
        _disposed = true;
        uint threadId = _hookThreadId;
        if (threadId != 0) PostThreadMessageW(threadId, WmQuit, 0, 0);
        lock (_gate) ClearOffer();
    }

    private void RunKeyboardHook(LoggingService? log)
    {
        PeekMessageW(out _, IntPtr.Zero, 0, 0, 0);
        _hookThreadId = GetCurrentThreadId();
        if (_disposed) return;
        IntPtr hook = SetWindowsHookExW(13, _hookProc, GetModuleHandleW(null), 0);
        if (hook == IntPtr.Zero)
        {
            log?.Warn($"Cannot monitor file clipboard paste: {Marshal.GetLastWin32Error()}");
            return;
        }
        try
        {
            while (GetMessageW(out _, IntPtr.Zero, 0, 0) > 0) { }
        }
        finally
        {
            UnhookWindowsHookEx(hook);
            _hookThreadId = 0;
        }
    }

    private IntPtr OnKeyboard(int code, IntPtr message, IntPtr data)
    {
        if (code == 0 && !_disposed && Marshal.ReadInt32(data) == VkV &&
            Marshal.ReadIntPtr(data, 16) != (IntPtr)ReplayMarker)
        {
            if (message == (IntPtr)0x101 && _swallowV)
            {
                _swallowV = false;
                return (IntPtr)1;
            }
            if (message == (IntPtr)0x100 &&
                (_swallowV || (KeyDown(VkControl) && !HasOtherModifiers() && TryBeginPaste())))
            {
                _swallowV = true;
                return (IntPtr)1;
            }
        }
        return CallNextHookEx(IntPtr.Zero, code, message, data);
    }

    private static bool KeyDown(int vk) => GetAsyncKeyState(vk) < 0;
    private static bool HasOtherModifiers() => KeyDown(0x10) || KeyDown(0x12) || KeyDown(0x5B) || KeyDown(0x5C);

    private static IntPtr GetFocusedWindow(IntPtr window)
    {
        var info = new GuiThreadInfo { Size = (uint)Marshal.SizeOf<GuiThreadInfo>() };
        return GetGUIThreadInfo(GetWindowThreadProcessId(window, IntPtr.Zero), ref info) ? info.Focus : IntPtr.Zero;
    }

    private static bool ReplayPaste()
    {
        Input[] keys = KeyDown(VkControl)
            ? [Input.Key(VkV), Input.Key(VkV, up: true)]
            : [Input.Key(VkControl), Input.Key(VkV), Input.Key(VkV, up: true), Input.Key(VkControl, up: true)];
        return SendInput((uint)keys.Length, keys, Marshal.SizeOf<Input>()) == keys.Length;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct GuiThreadInfo
    {
        public uint Size, Flags;
        public IntPtr Active, Focus, Capture, MenuOwner, MoveSize, Caret;
        public int Left, Top, Right, Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Message
    {
        public IntPtr Window;
        public uint Id;
        public UIntPtr WParam;
        public IntPtr LParam;
        public uint Time;
        public int X, Y;
        public uint Private;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Input
    {
        public uint Type;
        public InputData Data;

        public static Input Key(ushort key, bool up = false) => new()
        {
            Type = 1,
            Data = new InputData { Keyboard = new KeyboardInput
                { Key = key, Flags = up ? 2u : 0u, ExtraInfo = (UIntPtr)ReplayMarker } }
        };
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputData
    {
        [FieldOffset(0)] public KeyboardInput Keyboard;
        [FieldOffset(0)] public MouseInput Mouse;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput
    {
        public ushort Key, Scan;
        public uint Flags, Time;
        public UIntPtr ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int X, Y;
        public uint Data, Flags, Time;
        public UIntPtr ExtraInfo;
    }

    private delegate IntPtr HookProc(int code, IntPtr message, IntPtr data);
    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr SetWindowsHookExW(int id, HookProc proc, IntPtr module, uint threadId);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr message, IntPtr data);
    [DllImport("user32.dll")] private static extern bool PeekMessageW(out Message message, IntPtr window, uint min, uint max, uint remove);
    [DllImport("user32.dll")] private static extern int GetMessageW(out Message message, IntPtr window, uint min, uint max);
    [DllImport("user32.dll")] private static extern bool PostThreadMessageW(uint threadId, uint message, nuint wParam, nint lParam);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr processId);
    [DllImport("user32.dll")] private static extern bool GetGUIThreadInfo(uint threadId, ref GuiThreadInfo info);
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] inputs, int size);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll")] private static extern IntPtr GetModuleHandleW(string? name);
}
