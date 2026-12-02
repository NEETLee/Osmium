using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace Osmium.App.Helpers;

internal sealed class ChatVoiceRecorder : IDisposable
{
    public const int SampleRate = 16_000;
    public const short BitsPerSample = 16;
    public const short Channels = 1;
    public const int MaxDurationMs = 60_000;

    private const uint WaveMapper = 0xFFFFFFFF;
    private const uint CallbackEvent = 0x00050000;
    private const uint WhdrDone = 0x00000001;
    private const int BufferCount = 4;
    private const int BufferBytes = 3200; // 100 ms at 16 kHz / 16-bit / mono

    private readonly object _lock = new();
    private IntPtr _hWaveIn = IntPtr.Zero;
    private AutoResetEvent? _waveEvent;
    private Thread? _captureThread;
    private volatile bool _recording;
    private volatile bool _stopping;
    private MemoryStream? _pcmStream;
    private long _startTickMs;
    private byte[][]? _buffers;
    private GCHandle[]? _bufferHandles;
    private IntPtr[]? _headerPtrs;

    public event Action<double, int>? ProgressUpdated;
    public event Action? MaxDurationReached;

    public bool IsRecording => _recording;

    public bool Start(out string? errorMessage)
    {
        errorMessage = null;
        lock (_lock)
        {
            if (_recording) return true;
            _stopping = false;

            var format = new WaveFormatEx
            {
                wFormatTag = 1, // WAVE_FORMAT_PCM
                nChannels = Channels,
                nSamplesPerSec = SampleRate,
                wBitsPerSample = BitsPerSample,
                nBlockAlign = (short)(Channels * (BitsPerSample / 8)),
                nAvgBytesPerSec = SampleRate * Channels * (BitsPerSample / 8),
                cbSize = 0
            };

            var ev = new AutoResetEvent(false);
            uint rc = waveInOpen(out IntPtr hWaveIn, WaveMapper, ref format, ev.SafeWaitHandle.DangerousGetHandle(),
                IntPtr.Zero, CallbackEvent);
            if (rc != 0 || hWaveIn == IntPtr.Zero)
            {
                ev.Dispose();
                errorMessage = $"waveInOpen failed ({rc})";
                return false;
            }

            var buffers = new byte[BufferCount][];
            var handles = new GCHandle[BufferCount];
            var headerPtrs = new IntPtr[BufferCount];
            int hdrSize = Marshal.SizeOf<WaveHdr>();
            bool allocOk = true;

            for (int i = 0; i < BufferCount; i++)
            {
                buffers[i] = new byte[BufferBytes];
                handles[i] = GCHandle.Alloc(buffers[i], GCHandleType.Pinned);
                headerPtrs[i] = Marshal.AllocHGlobal(hdrSize);
                var hdr = new WaveHdr
                {
                    lpData = handles[i].AddrOfPinnedObject(),
                    dwBufferLength = (uint)BufferBytes
                };
                Marshal.StructureToPtr(hdr, headerPtrs[i], false);

                if (waveInPrepareHeader(hWaveIn, headerPtrs[i], (uint)hdrSize) != 0 ||
                    waveInAddBuffer(hWaveIn, headerPtrs[i], (uint)hdrSize) != 0)
                {
                    allocOk = false;
                    break;
                }
            }

            if (!allocOk || waveInStart(hWaveIn) != 0)
            {
                CleanupResources(hWaveIn, ev, buffers, handles, headerPtrs);
                errorMessage = "Microphone initialization failed";
                return false;
            }

            _hWaveIn = hWaveIn;
            _waveEvent = ev;
            _buffers = buffers;
            _bufferHandles = handles;
            _headerPtrs = headerPtrs;
            _pcmStream = new MemoryStream(64 * 1024);
            _startTickMs = Environment.TickCount64;
            _recording = true;

            _captureThread = new Thread(CaptureLoop)
            {
                IsBackground = true,
                Name = "OsmiumChatVoiceRec"
            };
            _captureThread.Start();
            return true;
        }
    }

    private void CaptureLoop()
    {
        int hdrSize = Marshal.SizeOf<WaveHdr>();
        bool maxFired = false;
        while (!_stopping)
        {
            var ev = _waveEvent;
            if (ev == null) break;
            ev.WaitOne(80);
            if (_stopping) break;

            IntPtr hWaveIn;
            byte[][]? buffers;
            IntPtr[]? headerPtrs;
            lock (_lock)
            {
                hWaveIn = _hWaveIn;
                buffers = _buffers;
                headerPtrs = _headerPtrs;
            }

            if (hWaveIn == IntPtr.Zero || buffers == null || headerPtrs == null) break;

            for (int i = 0; i < BufferCount; i++)
            {
                if (headerPtrs[i] == IntPtr.Zero) continue;
                var hdr = Marshal.PtrToStructure<WaveHdr>(headerPtrs[i]);
                if ((hdr.dwFlags & WhdrDone) == 0) continue;

                int recorded = (int)Math.Min(hdr.dwBytesRecorded, (uint)buffers[i].Length);
                double level = 0.0;
                int elapsedMs = 0;
                if (recorded > 0)
                {
                    level = ComputeRmsLevel(buffers[i], recorded);
                    lock (_lock)
                    {
                        if (_pcmStream != null && _pcmStream.Length + recorded <= SampleRate * 2 * (MaxDurationMs / 1000))
                        {
                            _pcmStream.Write(buffers[i], 0, recorded);
                        }

                        elapsedMs = (int)Math.Max(0, Environment.TickCount64 - _startTickMs);
                    }
                }
                else
                {
                    elapsedMs = (int)Math.Max(0, Environment.TickCount64 - _startTickMs);
                }

                if (!_stopping)
                {
                    hdr.dwFlags &= ~WhdrDone;
                    hdr.dwBytesRecorded = 0;
                    Marshal.StructureToPtr(hdr, headerPtrs[i], false);
                    waveInAddBuffer(hWaveIn, headerPtrs[i], (uint)hdrSize);
                }

                ProgressUpdated?.Invoke(level, Math.Min(elapsedMs, MaxDurationMs));

                if (!maxFired && elapsedMs >= MaxDurationMs)
                {
                    maxFired = true;
                    MaxDurationReached?.Invoke();
                    return;
                }
            }
        }
    }

    public (byte[]? WavBytes, int DurationMs) StopAndBuildWav()
    {
        byte[]? pcm = StopAndDrainPcm(keepData: true, out int durationMs);
        if (pcm == null || pcm.Length < 1600)
        {
            if (pcm != null) CryptographicOperations.ZeroMemory(pcm);
            return (null, 0);
        }

        try
        {
            byte[] wav = BuildWavFromPcm16Mono(pcm, SampleRate);
            int exactDurationMs = Math.Max(500, (int)Math.Round(pcm.Length / (double)(SampleRate * 2) * 1000.0));
            return (wav, Math.Clamp(Math.Max(durationMs, exactDurationMs), 500, MaxDurationMs));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(pcm);
        }
    }

    public void Cancel()
    {
        byte[]? discarded = StopAndDrainPcm(keepData: false, out _);
        if (discarded != null) CryptographicOperations.ZeroMemory(discarded);
    }

    private byte[]? StopAndDrainPcm(bool keepData, out int durationMs)
    {
        IntPtr hWaveIn;
        AutoResetEvent? ev;
        Thread? thread;
        byte[][]? buffers;
        GCHandle[]? handles;
        IntPtr[]? headerPtrs;
        MemoryStream? pcmStream;

        lock (_lock)
        {
            if (!_recording && _hWaveIn == IntPtr.Zero)
            {
                durationMs = 0;
                return null;
            }

            _stopping = true;
            _recording = false;
            hWaveIn = _hWaveIn;
            ev = _waveEvent;
            thread = _captureThread;
            buffers = _buffers;
            handles = _bufferHandles;
            headerPtrs = _headerPtrs;
            pcmStream = _pcmStream;
            durationMs = (int)Math.Max(0, Environment.TickCount64 - _startTickMs);

            _hWaveIn = IntPtr.Zero;
            _waveEvent = null;
            _captureThread = null;
            _buffers = null;
            _bufferHandles = null;
            _headerPtrs = null;
            _pcmStream = null;
        }

        try
        {
            ev?.Set();
        }
        catch
        {
        }

        if (hWaveIn != IntPtr.Zero)
        {
            try
            {
                waveInStop(hWaveIn);
                waveInReset(hWaveIn);
            }
            catch
            {
            }
        }

        if (thread != null && thread.IsAlive && thread != Thread.CurrentThread)
        {
            thread.Join(1200);
        }

        // Capture any final bytes left in completed buffers before cleanup.
        if (keepData && pcmStream != null && buffers != null && headerPtrs != null)
        {
            for (int i = 0; i < headerPtrs.Length; i++)
            {
                if (headerPtrs[i] == IntPtr.Zero) continue;
                var hdr = Marshal.PtrToStructure<WaveHdr>(headerPtrs[i]);
                int recorded = (int)Math.Min(hdr.dwBytesRecorded, (uint)buffers[i].Length);
                if (recorded > 0 && pcmStream.Length + recorded <= SampleRate * 2 * (MaxDurationMs / 1000))
                {
                    pcmStream.Write(buffers[i], 0, recorded);
                }
            }
        }

        CleanupResources(hWaveIn, ev, buffers, handles, headerPtrs);

        byte[]? result = null;
        if (pcmStream != null)
        {
            if (keepData && pcmStream.Length > 0)
            {
                result = pcmStream.ToArray();
            }

            if (pcmStream.TryGetBuffer(out var seg) && seg.Array != null)
            {
                CryptographicOperations.ZeroMemory(seg.Array);
            }

            pcmStream.Dispose();
        }

        return result;
    }

    private static void CleanupResources(
        IntPtr hWaveIn,
        AutoResetEvent? ev,
        byte[][]? buffers,
        GCHandle[]? handles,
        IntPtr[]? headerPtrs)
    {
        int hdrSize = Marshal.SizeOf<WaveHdr>();
        if (hWaveIn != IntPtr.Zero && headerPtrs != null)
        {
            for (int i = 0; i < headerPtrs.Length; i++)
            {
                if (headerPtrs[i] != IntPtr.Zero)
                {
                    try
                    {
                        waveInUnprepareHeader(hWaveIn, headerPtrs[i], (uint)hdrSize);
                    }
                    catch
                    {
                    }
                }
            }
        }

        if (hWaveIn != IntPtr.Zero)
        {
            try
            {
                waveInClose(hWaveIn);
            }
            catch
            {
            }
        }

        if (headerPtrs != null)
        {
            for (int i = 0; i < headerPtrs.Length; i++)
            {
                if (headerPtrs[i] != IntPtr.Zero)
                {
                    Marshal.FreeHGlobal(headerPtrs[i]);
                    headerPtrs[i] = IntPtr.Zero;
                }
            }
        }

        if (handles != null)
        {
            for (int i = 0; i < handles.Length; i++)
            {
                if (handles[i].IsAllocated) handles[i].Free();
            }
        }

        if (buffers != null)
        {
            for (int i = 0; i < buffers.Length; i++)
            {
                if (buffers[i] != null) CryptographicOperations.ZeroMemory(buffers[i]);
            }
        }

        ev?.Dispose();
    }

    private static double ComputeRmsLevel(byte[] pcm16, int count)
    {
        int samples = count / 2;
        if (samples <= 0) return 0.0;
        double sumSq = 0.0;
        for (int i = 0; i + 1 < count; i += 2)
        {
            short s = BinaryPrimitives.ReadInt16LittleEndian(pcm16.AsSpan(i, 2));
            double norm = s / 32768.0;
            sumSq += norm * norm;
        }

        double rms = Math.Sqrt(sumSq / samples);
        return Math.Clamp(rms * 3.5, 0.0, 1.0);
    }

    private static byte[] BuildWavFromPcm16Mono(byte[] pcm, int sampleRate)
    {
        byte[] wav = new byte[44 + pcm.Length];
        wav[0] = (byte)'R';
        wav[1] = (byte)'I';
        wav[2] = (byte)'F';
        wav[3] = (byte)'F';
        BinaryPrimitives.WriteInt32LittleEndian(wav.AsSpan(4, 4), 36 + pcm.Length);
        wav[8] = (byte)'W';
        wav[9] = (byte)'A';
        wav[10] = (byte)'V';
        wav[11] = (byte)'E';
        wav[12] = (byte)'f';
        wav[13] = (byte)'m';
        wav[14] = (byte)'t';
        wav[15] = (byte)' ';
        BinaryPrimitives.WriteInt32LittleEndian(wav.AsSpan(16, 4), 16);
        BinaryPrimitives.WriteInt16LittleEndian(wav.AsSpan(20, 2), 1); // PCM
        BinaryPrimitives.WriteInt16LittleEndian(wav.AsSpan(22, 2), Channels);
        BinaryPrimitives.WriteInt32LittleEndian(wav.AsSpan(24, 4), sampleRate);
        BinaryPrimitives.WriteInt32LittleEndian(wav.AsSpan(28, 4), sampleRate * Channels * (BitsPerSample / 8));
        BinaryPrimitives.WriteInt16LittleEndian(wav.AsSpan(32, 2), (short)(Channels * (BitsPerSample / 8)));
        BinaryPrimitives.WriteInt16LittleEndian(wav.AsSpan(34, 2), BitsPerSample);
        wav[36] = (byte)'d';
        wav[37] = (byte)'a';
        wav[38] = (byte)'t';
        wav[39] = (byte)'a';
        BinaryPrimitives.WriteInt32LittleEndian(wav.AsSpan(40, 4), pcm.Length);
        Buffer.BlockCopy(pcm, 0, wav, 44, pcm.Length);
        return wav;
    }

    public void Dispose() => Cancel();

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    internal struct WaveFormatEx
    {
        public short wFormatTag;
        public short nChannels;
        public int nSamplesPerSec;
        public int nAvgBytesPerSec;
        public short nBlockAlign;
        public short wBitsPerSample;
        public short cbSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct WaveHdr
    {
        public IntPtr lpData;
        public uint dwBufferLength;
        public uint dwBytesRecorded;
        public IntPtr dwUser;
        public uint dwFlags;
        public uint dwLoops;
        public IntPtr lpNext;
        public IntPtr reserved;
    }

    [DllImport("winmm.dll")]
    private static extern uint waveInOpen(out IntPtr hWaveIn, uint uDeviceId, ref WaveFormatEx lpFormat,
        IntPtr dwCallback, IntPtr dwInstance, uint fdwOpen);

    [DllImport("winmm.dll")]
    private static extern uint waveInPrepareHeader(IntPtr hWaveIn, IntPtr lpWaveInHdr, uint uSize);

    [DllImport("winmm.dll")]
    private static extern uint waveInUnprepareHeader(IntPtr hWaveIn, IntPtr lpWaveInHdr, uint uSize);

    [DllImport("winmm.dll")]
    private static extern uint waveInAddBuffer(IntPtr hWaveIn, IntPtr lpWaveInHdr, uint uSize);

    [DllImport("winmm.dll")]
    private static extern uint waveInStart(IntPtr hWaveIn);

    [DllImport("winmm.dll")]
    private static extern uint waveInStop(IntPtr hWaveIn);

    [DllImport("winmm.dll")]
    private static extern uint waveInReset(IntPtr hWaveIn);

    [DllImport("winmm.dll")]
    private static extern uint waveInClose(IntPtr hWaveIn);
}

internal sealed class ChatVoicePlayer : IDisposable
{
    private const uint WaveMapper = 0xFFFFFFFF;
    private const uint CallbackEvent = 0x00050000;
    private const uint WhdrDone = 0x00000001;

    private readonly object _lock = new();
    private CancellationTokenSource? _playCts;
    private IntPtr _hWaveOut = IntPtr.Zero;
    private Guid? _currentId;

    public event Action<Guid?, bool>? PlaybackStateChanged;

    public Guid? CurrentlyPlayingId
    {
        get
        {
            lock (_lock) return _currentId;
        }
    }

    public void TogglePlay(Guid messageId, byte[] wavBytes)
    {
        if (CurrentlyPlayingId == messageId)
        {
            Stop();
            return;
        }

        Stop();
        if (!TryParseWav(wavBytes, out var format, out int dataOffset, out int dataLen))
        {
            return;
        }

        byte[] pcmCopy = new byte[dataLen];
        Buffer.BlockCopy(wavBytes, dataOffset, pcmCopy, 0, dataLen);

        var cts = new CancellationTokenSource();
        lock (_lock)
        {
            _playCts = cts;
            _currentId = messageId;
        }

        PlaybackStateChanged?.Invoke(messageId, true);

        _ = Task.Run(() =>
        {
            IntPtr hOut = IntPtr.Zero;
            var ev = new AutoResetEvent(false);
            GCHandle pcmHandle = default;
            IntPtr hdrPtr = IntPtr.Zero;
            int hdrSize = Marshal.SizeOf<ChatVoiceRecorder.WaveHdr>();
            try
            {
                uint openRc = waveOutOpen(out hOut, WaveMapper, ref format, ev.SafeWaitHandle.DangerousGetHandle(),
                    IntPtr.Zero, CallbackEvent);
                if (openRc != 0 || hOut == IntPtr.Zero) return;

                lock (_lock)
                {
                    if (cts.IsCancellationRequested)
                    {
                        waveOutClose(hOut);
                        hOut = IntPtr.Zero;
                        return;
                    }

                    _hWaveOut = hOut;
                }

                pcmHandle = GCHandle.Alloc(pcmCopy, GCHandleType.Pinned);
                hdrPtr = Marshal.AllocHGlobal(hdrSize);
                var hdr = new ChatVoiceRecorder.WaveHdr
                {
                    lpData = pcmHandle.AddrOfPinnedObject(),
                    dwBufferLength = (uint)pcmCopy.Length
                };
                Marshal.StructureToPtr(hdr, hdrPtr, false);

                if (waveOutPrepareHeader(hOut, hdrPtr, (uint)hdrSize) != 0) return;
                if (waveOutWrite(hOut, hdrPtr, (uint)hdrSize) != 0) return;

                while (!cts.IsCancellationRequested)
                {
                    ev.WaitOne(60);
                    var cur = Marshal.PtrToStructure<ChatVoiceRecorder.WaveHdr>(hdrPtr);
                    if ((cur.dwFlags & WhdrDone) != 0) break;
                }
            }
            catch
            {
            }
            finally
            {
                if (hOut != IntPtr.Zero)
                {
                    try
                    {
                        waveOutReset(hOut);
                    }
                    catch
                    {
                    }

                    if (hdrPtr != IntPtr.Zero)
                    {
                        try
                        {
                            waveOutUnprepareHeader(hOut, hdrPtr, (uint)hdrSize);
                        }
                        catch
                        {
                        }
                    }

                    try
                    {
                        waveOutClose(hOut);
                    }
                    catch
                    {
                    }
                }

                if (hdrPtr != IntPtr.Zero) Marshal.FreeHGlobal(hdrPtr);
                if (pcmHandle.IsAllocated) pcmHandle.Free();
                CryptographicOperations.ZeroMemory(pcmCopy);
                ev.Dispose();

                bool notifyStop = false;
                lock (_lock)
                {
                    if (ReferenceEquals(_playCts, cts))
                    {
                        _hWaveOut = IntPtr.Zero;
                        _currentId = null;
                        _playCts = null;
                        notifyStop = true;
                    }
                }

                cts.Dispose();
                if (notifyStop)
                {
                    PlaybackStateChanged?.Invoke(null, false);
                }
            }
        });
    }

    public void Stop()
    {
        CancellationTokenSource? cts;
        IntPtr hOut;
        bool hadActive;
        lock (_lock)
        {
            cts = _playCts;
            hOut = _hWaveOut;
            hadActive = _currentId != null;
            _playCts = null;
            _hWaveOut = IntPtr.Zero;
            _currentId = null;
        }

        if (cts != null)
        {
            try
            {
                cts.Cancel();
            }
            catch
            {
            }
        }

        if (hOut != IntPtr.Zero)
        {
            try
            {
                waveOutReset(hOut);
            }
            catch
            {
            }
        }

        if (hadActive)
        {
            PlaybackStateChanged?.Invoke(null, false);
        }
    }

    private static bool TryParseWav(
        byte[] wav,
        out ChatVoiceRecorder.WaveFormatEx format,
        out int dataOffset,
        out int dataLen)
    {
        format = default;
        dataOffset = 0;
        dataLen = 0;
        if (wav == null || wav.Length < 44) return false;
        if (wav[0] != 'R' || wav[1] != 'I' || wav[2] != 'F' || wav[3] != 'F' ||
            wav[8] != 'W' || wav[9] != 'A' || wav[10] != 'V' || wav[11] != 'E')
        {
            return false;
        }

        bool foundFmt = false;
        int pos = 12;
        while (pos + 8 <= wav.Length)
        {
            string chunkId = $"{(char)wav[pos]}{(char)wav[pos + 1]}{(char)wav[pos + 2]}{(char)wav[pos + 3]}";
            int chunkSize = BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(pos + 4, 4));
            pos += 8;
            if (chunkSize < 0 || pos + chunkSize > wav.Length) break;

            if (chunkId == "fmt " && chunkSize >= 16)
            {
                format = new ChatVoiceRecorder.WaveFormatEx
                {
                    wFormatTag = BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(pos, 2)),
                    nChannels = BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(pos + 2, 2)),
                    nSamplesPerSec = BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(pos + 4, 4)),
                    nAvgBytesPerSec = BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(pos + 8, 4)),
                    nBlockAlign = BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(pos + 12, 2)),
                    wBitsPerSample = BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(pos + 14, 2)),
                    cbSize = 0
                };
                foundFmt = format.wFormatTag == 1 && format.nChannels is 1 or 2 &&
                           format.nSamplesPerSec is >= 8000 and <= 48000 &&
                           format.wBitsPerSample is 8 or 16;
            }
            else if (chunkId == "data" && foundFmt && chunkSize > 0)
            {
                dataOffset = pos;
                dataLen = chunkSize;
                return true;
            }

            pos += chunkSize + (chunkSize & 1);
        }

        return false;
    }

    public void Dispose() => Stop();

    [DllImport("winmm.dll")]
    private static extern uint waveOutOpen(out IntPtr hWaveOut, uint uDeviceId, ref ChatVoiceRecorder.WaveFormatEx lpFormat,
        IntPtr dwCallback, IntPtr dwInstance, uint fdwOpen);

    [DllImport("winmm.dll")]
    private static extern uint waveOutPrepareHeader(IntPtr hWaveOut, IntPtr lpWaveOutHdr, uint uSize);

    [DllImport("winmm.dll")]
    private static extern uint waveOutUnprepareHeader(IntPtr hWaveOut, IntPtr lpWaveOutHdr, uint uSize);

    [DllImport("winmm.dll")]
    private static extern uint waveOutWrite(IntPtr hWaveOut, IntPtr lpWaveOutHdr, uint uSize);

    [DllImport("winmm.dll")]
    private static extern uint waveOutReset(IntPtr hWaveOut);

    [DllImport("winmm.dll")]
    private static extern uint waveOutClose(IntPtr hWaveOut);
}
