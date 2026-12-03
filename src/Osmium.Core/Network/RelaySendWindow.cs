namespace Osmium.Core.Network;

internal sealed class RelaySendWindow
{
    private const int MinBytes = 64 * 1024;
    private const int DefaultMaxBytes = 1024 * 1024;
    private const long SampleIntervalMs = 250;
    private readonly int _maxBytes;
    private long _sent, _received, _sampleBytes, _sampleMs;
    private int _limit = 256 * 1024;

    public RelaySendWindow(int maxBytes = DefaultMaxBytes)
    {
        _maxBytes = Math.Clamp(maxBytes, 256 * 1024, 4096 * 1024);
    }

    public long InFlight => Math.Max(0, Interlocked.Read(ref _sent) - Interlocked.Read(ref _received));
    public int Available => (int)Math.Max(0, Volatile.Read(ref _limit) - InFlight);

    public void Sent(int bytes) => Interlocked.Add(ref _sent, bytes);


    public bool Acknowledge(long received, long nowMs)
    {
        if (received <= _received || received > Interlocked.Read(ref _sent)) return false;
        long elapsed = nowMs - _sampleMs;
        if (_sampleMs == 0 || elapsed >= SampleIntervalMs)
        {
            if (_sampleMs != 0 && elapsed > 0)
            {
                double halfSecondBytes = (received - _sampleBytes) * 500.0 / elapsed;
                Volatile.Write(ref _limit, (int)Math.Clamp(halfSecondBytes, MinBytes, _maxBytes));
            }

            _sampleMs = nowMs;
            _sampleBytes = received;
        }

        Interlocked.Exchange(ref _received, received);
        return true;
    }
}