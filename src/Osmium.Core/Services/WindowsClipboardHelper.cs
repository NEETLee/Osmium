using System.Buffers.Binary;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Text;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace Osmium.Core.Services;

public static class WindowsClipboardHelper
{
    private const uint CfDib = 8;
    private const uint CfUnicodeText = 13;
    private const uint CfHDrop = 15;
    private const uint CfDibV5 = 17;
    private const uint GmemMoveable = 0x0002;
    private const uint GmemZeroInit = 0x0040;
    private const uint DropEffectCopy = 1;

    private static readonly uint CfPreferredDropEffect = RegisterClipboardFormatW("Preferred DropEffect");
    private static readonly uint CfPng = RegisterClipboardFormatW("PNG");
    private static readonly uint CfOsmiumFileOffer = RegisterClipboardFormatW("Osmium File Clipboard Offer");

    public static string StagingRootDir
    {
        get;
    } = Path.Combine(Path.GetTempPath(), "OsmiumFileTransfer");

    public static uint GetSequenceNumber() => GetClipboardSequenceNumber();

    public static bool HasDropFiles() => IsClipboardFormatAvailable(CfHDrop);

    public static bool HasUnicodeText() => IsClipboardFormatAvailable(CfUnicodeText);

    public static bool HasDibImage() =>
        IsClipboardFormatAvailable(CfDib) ||
        IsClipboardFormatAvailable(CfDibV5) ||
        (CfPng != 0 && IsClipboardFormatAvailable(CfPng));

    public static bool IsInsideStagingDir(string path)
    {
        if (string.IsNullOrWhiteSpace(path)) return false;
        try
        {
            string fullRoot = Path.GetFullPath(StagingRootDir)
                .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
            string fullPath = Path.GetFullPath(path);
            return fullPath.StartsWith(fullRoot, StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    public static void CleanupOldStagingDirs(TimeSpan maxAge)
    {
        try
        {
            if (!Directory.Exists(StagingRootDir)) return;
            DateTime cutoff = DateTime.UtcNow - maxAge;
            foreach (string roleDir in Directory.EnumerateDirectories(StagingRootDir))
            {
                foreach (string batchDir in Directory.EnumerateDirectories(roleDir))
                {
                    try
                    {
                        var info = new DirectoryInfo(batchDir);
                        if (info.LastWriteTimeUtc < cutoff)
                        {
                            info.Delete(recursive: true);
                        }
                    }
                    catch
                    {
                    }
                }
            }
        }
        catch
        {
        }
    }

    public static long ClearAllStagingCache()
    {
        long freedBytes = 0;
        try
        {
            if (!Directory.Exists(StagingRootDir)) return 0;
            foreach (string file in Directory.EnumerateFiles(StagingRootDir, "*", SearchOption.AllDirectories))
            {
                try
                {
                    freedBytes += new FileInfo(file).Length;
                }
                catch
                {
                }
            }

            foreach (string entry in Directory.EnumerateFileSystemEntries(StagingRootDir))
            {
                try
                {
                    if (Directory.Exists(entry))
                        Directory.Delete(entry, recursive: true);
                    else if (File.Exists(entry))
                        File.Delete(entry);
                }
                catch
                {
                }
            }
        }
        catch
        {
        }

        return freedBytes;
    }

    public static bool TryReadText(out string text)
    {
        text = string.Empty;
        if (!IsClipboardFormatAvailable(CfUnicodeText)) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hData = GetClipboardData(CfUnicodeText);
            if (hData == IntPtr.Zero) return false;
            IntPtr ptr = GlobalLock(hData);
            if (ptr == IntPtr.Zero) return false;
            try
            {
                text = Marshal.PtrToStringUni(ptr) ?? string.Empty;
                return true;
            }
            finally
            {
                GlobalUnlock(hData);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TrySetText(string text, Action<uint>? onBeforeClose = null)
    {
        text ??= string.Empty;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (!EmptyClipboard()) return false;

            byte[] bytes = Encoding.Unicode.GetBytes(text + "\0");
            IntPtr hGlobal = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)bytes.Length);
            if (hGlobal == IntPtr.Zero) return false;

            IntPtr ptr = GlobalLock(hGlobal);
            if (ptr == IntPtr.Zero)
            {
                GlobalFree(hGlobal);
                return false;
            }

            try
            {
                Marshal.Copy(bytes, 0, ptr, bytes.Length);
            }
            finally
            {
                GlobalUnlock(hGlobal);
            }

            if (SetClipboardData(CfUnicodeText, hGlobal) == IntPtr.Zero)
            {
                GlobalFree(hGlobal);
                return false;
            }

            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TryReadDib(int maxRawBytes, out byte[] dibBytes)
    {
        dibBytes = [];
        int cap = Math.Max(1024, maxRawBytes);
        byte[]? pngBytes = null;

        if (!HasDibImage()) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (TryReadFormatLocked(CfDib, cap, out byte[] raw) && raw.Length >= 40)
            {
                dibBytes = raw;
                return true;
            }

            if (TryReadFormatLocked(CfDibV5, cap, out raw) && raw.Length >= 40)
            {
                dibBytes = raw;
                return true;
            }

            if (CfPng != 0 && TryReadFormatLocked(CfPng, cap, out raw) && raw.Length >= 8)
            {
                pngBytes = raw;
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }

        return pngBytes != null && TryConvertPngToDib(pngBytes, cap, out dibBytes);
    }

    public static bool TrySetDib(byte[] dibBytes, Action<uint>? onBeforeClose = null)
    {
        if (dibBytes == null || dibBytes.Length < 40) return false;


        TryConvertDibToPng(dibBytes, out byte[]? pngBytes);
        uint headerSize = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes);
        uint primaryDibFormat = headerSize == 124 ? CfDibV5 : CfDib;

        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (!EmptyClipboard()) return false;
            if (!TryWriteFormatLocked(primaryDibFormat, dibBytes)) return false;

            if (CfPng != 0 && pngBytes != null && pngBytes.Length >= 8)
            {
                TryWriteFormatLocked(CfPng, pngBytes);
            }

            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    private static bool TryReadFormatLocked(uint format, int maxBytes, out byte[] data)
    {
        data = [];
        if (!IsClipboardFormatAvailable(format)) return false;
        IntPtr hData = GetClipboardData(format);
        if (hData == IntPtr.Zero) return false;

        nuint size = GlobalSize(hData);
        if (size == 0 || size > (nuint)maxBytes) return false;

        IntPtr ptr = GlobalLock(hData);
        if (ptr == IntPtr.Zero) return false;
        try
        {
            data = new byte[(int)size];
            Marshal.Copy(ptr, data, 0, data.Length);
            return true;
        }
        finally
        {
            GlobalUnlock(hData);
        }
    }

    private static bool TryWriteFormatLocked(uint format, byte[] data)
    {
        IntPtr hGlobal = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)data.Length);
        if (hGlobal == IntPtr.Zero) return false;

        IntPtr ptr = GlobalLock(hGlobal);
        if (ptr == IntPtr.Zero)
        {
            GlobalFree(hGlobal);
            return false;
        }

        try
        {
            Marshal.Copy(data, 0, ptr, data.Length);
        }
        finally
        {
            GlobalUnlock(hGlobal);
        }

        if (SetClipboardData(format, hGlobal) == IntPtr.Zero)
        {
            GlobalFree(hGlobal);
            return false;
        }

        return true;
    }

    public static byte[]? BuildBmpFromDib(byte[] dibBytes)
    {
        if (dibBytes == null || dibBytes.Length < 40) return null;
        uint header = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes.AsSpan(0, 4));
        if (header is not (40 or 52 or 56 or 108 or 124) || header >= dibBytes.Length) return null;

        int width = BinaryPrimitives.ReadInt32LittleEndian(dibBytes.AsSpan(4, 4));
        int height = Math.Abs(BinaryPrimitives.ReadInt32LittleEndian(dibBytes.AsSpan(8, 4)));
        ushort depth = BinaryPrimitives.ReadUInt16LittleEndian(dibBytes.AsSpan(14, 2));
        uint compression = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes.AsSpan(16, 4));
        if (width <= 0 || height <= 0 || depth is not (1 or 4 or 8 or 16 or 24 or 32) ||
            compression is not (0 or 3 or 6))
        {
            return null;
        }

        uint palette = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes.AsSpan(32, 4));
        if (palette > 256) return null;

        long paletteEntries = palette == 0 && depth <= 8 ? (1L << depth) : palette;
        long maskBytes = header == 40 && compression != 0 ? (compression == 6 ? 16L : 12L) : 0L;
        long pixelOffset = header + paletteEntries * 4L + maskBytes;
        long rowBytes = ((width * (long)depth + 31L) / 32L) * 4L;
        if (pixelOffset + rowBytes * height > dibBytes.Length) return null;

        const int bmpHeaderSize = 14;
        byte[] bmp = new byte[bmpHeaderSize + dibBytes.Length];
        bmp[0] = (byte)'B';
        bmp[1] = (byte)'M';
        BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(2, 4), (uint)bmp.Length);
        BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(10, 4), (uint)(bmpHeaderSize + pixelOffset));
        System.Buffer.BlockCopy(dibBytes, 0, bmp, bmpHeaderSize, dibBytes.Length);
        return bmp;
    }

    public static bool TryConvertPngToDib(byte[] pngBytes, int maxRawBytes, out byte[] dibBytes)
    {
        dibBytes = [];
        if (pngBytes == null || pngBytes.Length < 8) return false;
        try
        {
            using var ras = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(ras.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(pngBytes);
                writer.StoreAsync().AsTask().GetAwaiter().GetResult();
                writer.DetachStream();
            }

            ras.Seek(0);
            var decoder = BitmapDecoder.CreateAsync(ras).AsTask().GetAwaiter().GetResult();
            int w = checked((int)decoder.PixelWidth);
            int h = checked((int)decoder.PixelHeight);
            long pixelBytes = (long)w * h * 4L;
            if (w <= 0 || h <= 0 || pixelBytes + 40 > maxRawBytes) return false;

            var pixelData = decoder.GetPixelDataAsync(
                BitmapPixelFormat.Bgra8,
                BitmapAlphaMode.Straight,
                new BitmapTransform(),
                ExifOrientationMode.RespectExifOrientation,
                ColorManagementMode.DoNotColorManage).AsTask().GetAwaiter().GetResult();
            byte[] src = pixelData.DetachPixelData();
            if (src.Length < pixelBytes) return false;

            byte[] dib = new byte[40 + (int)pixelBytes];
            BinaryPrimitives.WriteUInt32LittleEndian(dib.AsSpan(0, 4), 40);
            BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(4, 4), w);
            BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(8, 4), h);
            BinaryPrimitives.WriteUInt16LittleEndian(dib.AsSpan(12, 2), 1);
            BinaryPrimitives.WriteUInt16LittleEndian(dib.AsSpan(14, 2), 32);
            BinaryPrimitives.WriteUInt32LittleEndian(dib.AsSpan(16, 4), 0);
            BinaryPrimitives.WriteUInt32LittleEndian(dib.AsSpan(20, 4), (uint)pixelBytes);

            int rowBytes = w * 4;
            for (int y = 0; y < h; y++)
            {
                System.Buffer.BlockCopy(src, (h - 1 - y) * rowBytes, dib, 40 + y * rowBytes, rowBytes);
            }

            dibBytes = dib;
            return true;
        }
        catch
        {
            return false;
        }
    }

    public static bool TryConvertDibToPng(byte[] dibBytes, out byte[]? pngBytes)
    {
        pngBytes = null;
        byte[]? bmp = BuildBmpFromDib(dibBytes);
        if (bmp == null) return false;
        try
        {
            using var inStream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(inStream.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(bmp);
                writer.StoreAsync().AsTask().GetAwaiter().GetResult();
                writer.DetachStream();
            }

            inStream.Seek(0);
            var decoder = BitmapDecoder.CreateAsync(inStream).AsTask().GetAwaiter().GetResult();
            var pixelData = decoder.GetPixelDataAsync(
                BitmapPixelFormat.Bgra8,
                BitmapAlphaMode.Straight,
                new BitmapTransform(),
                ExifOrientationMode.IgnoreExifOrientation,
                ColorManagementMode.DoNotColorManage).AsTask().GetAwaiter().GetResult();
            byte[] pixels = pixelData.DetachPixelData();

            using var outStream = new InMemoryRandomAccessStream();
            var encoder = BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, outStream)
                .AsTask().GetAwaiter().GetResult();
            encoder.SetPixelData(
                BitmapPixelFormat.Bgra8,
                BitmapAlphaMode.Straight,
                decoder.PixelWidth,
                decoder.PixelHeight,
                96.0,
                96.0,
                pixels);
            encoder.FlushAsync().AsTask().GetAwaiter().GetResult();

            uint outLen = checked((uint)outStream.Size);
            if (outLen < 8) return false;
            outStream.Seek(0);
            byte[] result = new byte[outLen];
            using (var reader = new DataReader(outStream.GetInputStreamAt(0)))
            {
                reader.LoadAsync(outLen).AsTask().GetAwaiter().GetResult();
                reader.ReadBytes(result);
                reader.DetachStream();
            }

            pngBytes = result;
            return true;
        }
        catch
        {
            return false;
        }
    }

    public static bool TryReadDropFiles(out List<string> paths) => TryReadDropFiles(out paths, out _);

    internal static bool TryReadDropFiles(out List<string> paths, out uint sequence)
    {
        paths = [];
        sequence = 0;
        if (!IsClipboardFormatAvailable(CfHDrop)) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hDrop = GetClipboardData(CfHDrop);
            if (hDrop == IntPtr.Zero) return false;

            uint count = DragQueryFileW(hDrop, 0xFFFFFFFF, null, 0);
            if (count == 0 || count > 4096) return false;

            var result = new List<string>((int)count);
            for (uint i = 0; i < count; i++)
            {
                uint charLen = DragQueryFileW(hDrop, i, null, 0);
                if (charLen == 0 || charLen > 32767) continue;
                var sb = new StringBuilder((int)charLen + 2);
                if (DragQueryFileW(hDrop, i, sb, (uint)sb.Capacity) > 0)
                {
                    string p = sb.ToString();
                    if (File.Exists(p) || Directory.Exists(p))
                    {
                        result.Add(p);
                    }
                }
            }

            if (result.Count == 0) return false;
            paths = result;
            sequence = GetClipboardSequenceNumber();
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    internal static uint? SetFileOffer(Action<uint> onBeforeClose)
    {
        if (CfOsmiumFileOffer == 0 || !TryOpenClipboardForWrite(out IntPtr owner)) return null;
        try
        {
            if (!EmptyClipboard() || !TryWriteFormatLocked(CfOsmiumFileOffer, [1])) return null;
            uint sequence = GetClipboardSequenceNumber();
            onBeforeClose(sequence);
            return sequence;
        }
        finally
        {
            CloseClipboard();
            DestroyWindow(owner);
        }
    }

    internal static void ClearFileOffer(uint sequence, Action<uint> onBeforeClose)
    {
        if (!TryOpenClipboardForWrite(out IntPtr owner)) return;
        try
        {
            if (GetClipboardSequenceNumber() == sequence && EmptyClipboard())
                onBeforeClose(GetClipboardSequenceNumber());
        }
        finally
        {
            CloseClipboard();
            DestroyWindow(owner);
        }
    }

    public static bool TrySetDropFiles(IReadOnlyList<string> paths, Action<uint>? onBeforeClose = null,
        uint? expectedSequence = null)
    {
        if (paths == null || paths.Count == 0) return false;

        var valid = new List<string>(paths.Count);
        foreach (string p in paths)
        {
            if (!string.IsNullOrWhiteSpace(p) && (File.Exists(p) || Directory.Exists(p)))
            {
                valid.Add(Path.GetFullPath(p));
            }
        }

        if (valid.Count == 0) return false;

        var sb = new StringBuilder();
        foreach (string p in valid)
        {
            sb.Append(p);
            sb.Append('\0');
        }

        sb.Append('\0');

        byte[] pathBytes = Encoding.Unicode.GetBytes(sb.ToString());
        int dropFilesSize = Marshal.SizeOf<DropFilesStruct>();
        int totalBytes = dropFilesSize + pathBytes.Length;

        if (!TryOpenClipboardForWrite(out IntPtr owner)) return false;
        try
        {
            if (expectedSequence.HasValue && GetClipboardSequenceNumber() != expectedSequence.Value) return false;
            if (!EmptyClipboard()) return false;

            IntPtr hDrop = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)totalBytes);
            if (hDrop == IntPtr.Zero) return false;

            IntPtr dropPtr = GlobalLock(hDrop);
            if (dropPtr == IntPtr.Zero)
            {
                GlobalFree(hDrop);
                return false;
            }

            try
            {
                var df = new DropFilesStruct
                {
                    PFiles = (uint)dropFilesSize,
                    PtX = 0,
                    PtY = 0,
                    FNc = 0,
                    FWide = 1
                };
                Marshal.StructureToPtr(df, dropPtr, fDeleteOld: false);
                Marshal.Copy(pathBytes, 0, IntPtr.Add(dropPtr, dropFilesSize), pathBytes.Length);
            }
            finally
            {
                GlobalUnlock(hDrop);
            }

            if (SetClipboardData(CfHDrop, hDrop) == IntPtr.Zero)
            {
                GlobalFree(hDrop);
                return false;
            }

            if (CfPreferredDropEffect != 0)
            {
                IntPtr hEffect = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)4);
                if (hEffect != IntPtr.Zero)
                {
                    IntPtr effPtr = GlobalLock(hEffect);
                    if (effPtr != IntPtr.Zero)
                    {
                        try
                        {
                            Marshal.WriteInt32(effPtr, unchecked((int)DropEffectCopy));
                        }
                        finally
                        {
                            GlobalUnlock(hEffect);
                        }

                        if (SetClipboardData(CfPreferredDropEffect, hEffect) == IntPtr.Zero)
                        {
                            GlobalFree(hEffect);
                        }
                    }
                    else
                    {
                        GlobalFree(hEffect);
                    }
                }
            }

            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
            DestroyWindow(owner);
        }
    }

    public static byte[] CompressDib(byte[] dibBytes)
    {
        using var ms = new MemoryStream(Math.Max(1024, dibBytes.Length / 4));
        using (var ds = new DeflateStream(ms, CompressionLevel.Optimal, leaveOpen: true))
        {
            ds.Write(dibBytes, 0, dibBytes.Length);
        }

        return ms.ToArray();
    }

    public static byte[]? DecompressDib(byte[] compressed, int maxOutputBytes)
    {
        if (compressed == null || compressed.Length == 0) return null;
        try
        {
            using var input = new MemoryStream(compressed);
            using var ds = new DeflateStream(input, CompressionMode.Decompress);
            using var output = new MemoryStream();
            byte[] buffer = new byte[16384];
            int total = 0;
            int read;
            while ((read = ds.Read(buffer, 0, buffer.Length)) > 0)
            {
                total += read;
                if (total > maxOutputBytes) return null;
                output.Write(buffer, 0, read);
            }

            return output.ToArray();
        }
        catch
        {
            return null;
        }
    }

    private static bool TryOpenClipboardForWrite(out IntPtr owner)
    {
        owner = CreateWindowExW(0, "STATIC", null, 0, 0, 0, 0, 0, new IntPtr(-3),
            IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (owner == IntPtr.Zero) return false;
        if (TryOpenClipboardWithRetry(owner)) return true;
        DestroyWindow(owner);
        return false;
    }

    private static bool TryOpenClipboardWithRetry(IntPtr owner = default)
    {
        for (int attempt = 0; attempt < 10; attempt++)
        {
            if (OpenClipboard(owner)) return true;
            Thread.Sleep(15);
        }

        return false;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DropFilesStruct
    {
        public uint PFiles;
        public int PtX;
        public int PtY;
        public int FNc;
        public int FWide;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool OpenClipboard(IntPtr hWndNewOwner);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr CreateWindowExW(uint exStyle, string className, string? name, uint style,
        int x, int y, int width, int height, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr parameter);

    [DllImport("user32.dll")]
    private static extern bool DestroyWindow(IntPtr window);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseClipboard();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EmptyClipboard();

    [DllImport("user32.dll")]
    private static extern IntPtr GetClipboardData(uint uFormat);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);

    [DllImport("user32.dll")]
    private static extern bool IsClipboardFormatAvailable(uint format);

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint RegisterClipboardFormatW(string lpszFormat);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern uint DragQueryFileW(IntPtr hDrop, uint iFile, StringBuilder? lpszFile, uint cch);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalLock(IntPtr hMem);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GlobalUnlock(IntPtr hMem);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalFree(IntPtr hMem);

    [DllImport("kernel32.dll")]
    private static extern nuint GlobalSize(IntPtr hMem);
}
