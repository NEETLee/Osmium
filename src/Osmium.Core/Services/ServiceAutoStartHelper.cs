using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Microsoft.Win32;
using Osmium.Core.Helpers;
using Osmium.Core.Interop;
using Osmium.Core.Models;

namespace Osmium.Core.Services;

public static partial class ServiceAutoStartHelper
{
    public const string RegistryKeyPath = @"SOFTWARE\Osmium";
    public const string RegistryEnabledValue = "ServiceAutoStart";
    public const string RegistryDataDirValue = "ServiceDataDir";
    public const string ServiceSessionFileName = "osmium_account_session.svc.dat";
    public const string ServiceIdentityFileName = "osmium_identity.svc.dat";

    public const string DesktopUiActiveMutexName = @"Global\OsmiumDesktopUiActive";
    public const string ServiceHostYieldEventName = @"Global\OsmiumServiceHostYield";
    public const string ServiceHostForceYieldEventName = @"Global\OsmiumServiceHostForceYield";
    public const string ServiceHostStopEventName = @"Global\OsmiumServiceHostStop";
    public const string ServiceHostStreamingEventName = @"Global\OsmiumServiceHostStreaming";

    private const string SharedSyncSddl = "D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;AU)";
    private const uint TokenQuery = 0x0008;
    private const int TokenUserClass = 1;
    private const uint SddlRevision1 = 1;
    private const uint EventModifyState = 0x0002;
    private const uint Synchronize = 0x00100000;
    private const uint WaitObject0 = 0x00000000;
    private const int ErrorAlreadyExists = 183;

    [GeneratedRegex(@"^S-1-5-[0-9\-]{5,120}$", RegexOptions.Compiled)]
    private static partial Regex ValidSidRegex();

    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes
    {
        public int Length;
        public IntPtr SecurityDescriptor;
        public bool InheritHandle;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SidAndAttributes
    {
        public IntPtr Sid;
        public uint Attributes;
    }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(
        string stringSecurityDescriptor,
        uint stringSdRevision,
        out IntPtr securityDescriptor,
        out uint securityDescriptorSize);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(
        IntPtr tokenHandle,
        int tokenInformationClass,
        IntPtr tokenInformation,
        int tokenInformationLength,
        out int returnLength);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool ConvertSidToStringSidW(IntPtr sid, out IntPtr stringSid);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateMutexW(ref SecurityAttributes lpMutexAttributes, bool bInitialOwner,
        string lpName);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr OpenMutexW(uint dwDesiredAccess, bool bInheritHandle, string lpName);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateEventW(ref SecurityAttributes lpEventAttributes, bool bManualReset,
        bool bInitialState, string lpName);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr OpenEventW(uint dwDesiredAccess, bool bInheritHandle, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetEvent(IntPtr hEvent);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ResetEvent(IntPtr hEvent);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr hMem);

    public static string GetDefaultServiceProfileDirectory()
    {
        return Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            "Osmium",
            "ServiceProfile");
    }

    public static string GetServiceProfileDirectory()
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(RegistryKeyPath, writable: false);
            string? configured = key?.GetValue(RegistryDataDirValue) as string;
            if (!string.IsNullOrWhiteSpace(configured))
            {
                return configured.Trim();
            }
        }
        catch
        {
        }

        return GetDefaultServiceProfileDirectory();
    }

    public static bool IsServiceAutoStartEnabled()
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(RegistryKeyPath, writable: false);
            if (key?.GetValue(RegistryEnabledValue) is int val)
            {
                return val != 0;
            }
        }
        catch
        {
        }

        return false;
    }

    public static string? GetCurrentUserSidString()
    {
        if (!OpenProcessToken(Process.GetCurrentProcess().Handle, TokenQuery, out IntPtr token))
        {
            return null;
        }

        try
        {
            GetTokenInformation(token, TokenUserClass, IntPtr.Zero, 0, out int len);
            if (len <= 0) return null;

            IntPtr buf = Marshal.AllocHGlobal(len);
            try
            {
                if (!GetTokenInformation(token, TokenUserClass, buf, len, out _))
                {
                    return null;
                }

                var user = Marshal.PtrToStructure<SidAndAttributes>(buf);
                if (user.Sid == IntPtr.Zero) return null;

                if (!ConvertSidToStringSidW(user.Sid, out IntPtr strPtr) || strPtr == IntPtr.Zero)
                {
                    return null;
                }

                try
                {
                    return Marshal.PtrToStringUni(strPtr);
                }
                finally
                {
                    LocalFree(strPtr);
                }
            }
            finally
            {
                Marshal.FreeHGlobal(buf);
            }
        }
        finally
        {
            CloseHandle(token);
        }
    }

    public static bool EnableServiceAutoStartElevated(string? sourceDataDir, string? ownerSid)
    {
        try
        {
            string serviceRoot = GetDefaultServiceProfileDirectory();
            Directory.CreateDirectory(serviceRoot);
            RejectReparsePoint(serviceRoot);

            ApplyRestrictedDirectoryAcl(serviceRoot, ownerSid);
            string? source = string.IsNullOrWhiteSpace(sourceDataDir) ? null : Path.GetFullPath(sourceDataDir);
            if (source != null && !Directory.Exists(source)) return false;
            var endpoint = ServerEndpoint.ReadSelection(source ?? serviceRoot);
            string profileDir = EnsureProfileDirectory(serviceRoot, endpoint);

            if (source != null && !string.Equals(Path.TrimEndingDirectorySeparator(source), profileDir,
                    StringComparison.OrdinalIgnoreCase))
            {
                CopyFileAtomicSafe(Path.Combine(source, "settings.json"),
                    Path.Combine(profileDir, "settings.json"));
                string wallpaper = WindowsWallpaperHelper.PrivacyWallpaperFileName;
                CopyFileAtomicSafe(Path.Combine(source, wallpaper), Path.Combine(profileDir, wallpaper));

                string stagedSvcIdentity = Path.Combine(source, ServiceIdentityFileName);
                if (!File.Exists(stagedSvcIdentity)) return false;
                CopyFileAtomicSafe(stagedSvcIdentity, Path.Combine(profileDir, ServiceIdentityFileName));
                File.Delete(stagedSvcIdentity);

                File.Delete(Path.Combine(profileDir, "identity.json"));

                string stagedSvcSession = Path.Combine(source, ServiceSessionFileName);
                if (File.Exists(stagedSvcSession))
                {
                    CopyFileAtomicSafe(stagedSvcSession, Path.Combine(profileDir, ServiceSessionFileName));
                    File.Delete(stagedSvcSession);
                }
                else
                {
                    File.Delete(Path.Combine(profileDir, ServiceSessionFileName));
                }
            }

            endpoint.WriteSelection(serviceRoot);
            using (var key = Registry.LocalMachine.CreateSubKey(RegistryKeyPath, writable: true))
            {
                if (key == null) return false;
                key.SetValue(RegistryDataDirValue, serviceRoot, RegistryValueKind.String);
                key.SetValue(RegistryEnabledValue, 1, RegistryValueKind.DWord);
            }

            bool svcRunning = NativeMethods.Osmium_IsSystemServiceRunning() != 0;
            if (!svcRunning)
            {
                svcRunning = NativeMethods.Osmium_InstallSystemService() != 0;
            }

            return svcRunning;
        }
        catch
        {
            return false;
        }
    }

    public static bool DisableServiceAutoStartElevated()
    {
        try
        {
            using (var key = Registry.LocalMachine.CreateSubKey(RegistryKeyPath, writable: true))
            {
                key?.SetValue(RegistryEnabledValue, 0, RegistryValueKind.DWord);
            }

            SignalEventByName(ServiceHostStopEventName);

            RemoveProfileCredentials(GetServiceProfileDirectory());

            return true;
        }
        catch
        {
            return false;
        }
    }

    public static void SelectServer(ServerEndpoint endpoint)
    {
        if (!IsServiceAutoStartEnabled()) return;
        string root = GetServiceProfileDirectory();
        EnsureProfileDirectory(root, endpoint);
        endpoint.WriteSelection(root);
        SignalServiceHostYield(force: true);
    }

    public static void SyncProfileFileToService(string sourceFilePath, string targetFileName, ServerEndpoint endpoint)
    {
        if (targetFileName != "settings.json" && targetFileName != WindowsWallpaperHelper.PrivacyWallpaperFileName)
            throw new ArgumentException("Unexpected service profile filename.", nameof(targetFileName));
        MirrorToEnabledService(endpoint, directory => CopyFileAtomicSafe(sourceFilePath, Path.Combine(directory, targetFileName)));
    }

    public static void WriteServiceIdentityBytes(byte[] protectedBytes, ServerEndpoint endpoint)
    {
        MirrorToEnabledService(endpoint, directory =>
        {
            DpapiStorageHelper.WriteBytesAtomic(Path.Combine(directory, ServiceIdentityFileName), protectedBytes);
            File.Delete(Path.Combine(directory, "identity.json"));
        });
    }

    public static void WriteServiceSessionBytes(byte[] protectedBytes, ServerEndpoint endpoint)
    {
        MirrorToEnabledService(endpoint, directory =>
            DpapiStorageHelper.WriteBytesAtomic(Path.Combine(directory, ServiceSessionFileName), protectedBytes));
    }

    // A desktop user can run the app without owning the machine's unattended profile.
    private static void MirrorToEnabledService(ServerEndpoint endpoint, Action<string> write)
    {
        if (!IsServiceAutoStartEnabled()) return;
        try
        {
            write(EnsureProfileDirectory(GetServiceProfileDirectory(), endpoint));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Trace.TraceWarning("Could not sync the unattended profile: {0}", ex.Message);
        }
    }

    public static void RemoveServiceSessionFile(ServerEndpoint endpoint)
    {
        string root = GetServiceProfileDirectory();
        string directory = endpoint.GetProfileDirectory(root);
        if (!Directory.Exists(directory)) return;
        EnsureProfileDirectory(root, endpoint);
        File.Delete(Path.Combine(directory, ServiceSessionFileName));
    }

    private static string EnsureProfileDirectory(string root, ServerEndpoint endpoint)
    {
        RejectReparsePoint(root);
        string directory = endpoint.GetProfileDirectory(root);
        if (!string.Equals(directory, root, StringComparison.OrdinalIgnoreCase))
        {
            string instances = Path.GetDirectoryName(directory)!;
            Directory.CreateDirectory(instances);
            RejectReparsePoint(instances);
            Directory.CreateDirectory(directory);
            RejectReparsePoint(directory);
        }
        return directory;
    }

    private static void RejectReparsePoint(string directory)
    {
        if ((File.GetAttributes(directory) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("Unexpected reparse point in the service profile.");
    }

    private static void RemoveProfileCredentials(string root)
    {
        if (!Directory.Exists(root)) return;
        RejectReparsePoint(root);
        RemoveCredentials(root);
        var instances = new DirectoryInfo(Path.Combine(root, "instances"));
        if (!instances.Exists) return;
        RejectReparsePoint(instances.FullName);
        foreach (var profile in instances.EnumerateDirectories())
        {
            if (profile.Name.Length != 64 || !profile.Name.All(char.IsAsciiHexDigitLower)) continue;
            RejectReparsePoint(profile.FullName);
            RemoveCredentials(profile.FullName);
        }

        static void RemoveCredentials(string directory)
        {
            File.Delete(Path.Combine(directory, ServiceSessionFileName));
            File.Delete(Path.Combine(directory, ServiceIdentityFileName));
            File.Delete(Path.Combine(directory, "identity.json"));
        }
    }

    public static IntPtr CreateSharedEvent(string name, bool manualReset, bool initialState)
    {
        IntPtr sd = IntPtr.Zero;
        try
        {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(SharedSyncSddl, SddlRevision1, out sd, out _);
            var sa = new SecurityAttributes
            {
                Length = Marshal.SizeOf<SecurityAttributes>(),
                SecurityDescriptor = sd,
                InheritHandle = false
            };
            return CreateEventW(ref sa, manualReset, initialState, name);
        }
        finally
        {
            if (sd != IntPtr.Zero) LocalFree(sd);
        }
    }

    public static IDisposable? AcquireDesktopUiActiveMutex()
    {
        IntPtr sd = IntPtr.Zero;
        try
        {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(SharedSyncSddl, SddlRevision1, out sd, out _);
            var sa = new SecurityAttributes
            {
                Length = Marshal.SizeOf<SecurityAttributes>(),
                SecurityDescriptor = sd,
                InheritHandle = false
            };
            IntPtr hMutex = CreateMutexW(ref sa, true, DesktopUiActiveMutexName);
            int error = Marshal.GetLastWin32Error();
            if (hMutex == IntPtr.Zero)
            {
                throw new System.ComponentModel.Win32Exception(error);
            }
            if (error == ErrorAlreadyExists)
            {
                CloseHandle(hMutex);
                return null;
            }
            return new NativeHandleGuard(hMutex);
        }
        finally
        {
            if (sd != IntPtr.Zero) LocalFree(sd);
        }
    }

    public static bool IsDesktopUiActive()
    {
        IntPtr h = OpenMutexW(Synchronize, false, DesktopUiActiveMutexName);
        if (h == IntPtr.Zero) return false;
        CloseHandle(h);
        return true;
    }

    public static bool IsServiceHostStreaming()
    {
        IntPtr h = OpenEventW(Synchronize, false, ServiceHostStreamingEventName);
        if (h == IntPtr.Zero) return false;
        try
        {
            return WaitForSingleObject(h, 0) == WaitObject0;
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static void SignalServiceHostYield(bool force)
    {
        SignalEventByName(force ? ServiceHostForceYieldEventName : ServiceHostYieldEventName);
    }

    public static void SignalEventByName(string name)
    {
        IntPtr h = OpenEventW(EventModifyState, false, name);
        if (h == IntPtr.Zero) return;
        try
        {
            SetEvent(h);
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static void SetNativeEventState(IntPtr handle, bool signaled)
    {
        if (handle == IntPtr.Zero) return;
        if (signaled) SetEvent(handle);
        else ResetEvent(handle);
    }

    public static void CloseNativeHandle(IntPtr handle)
    {
        if (handle != IntPtr.Zero) CloseHandle(handle);
    }

    public static bool IsNativeEventSignaled(IntPtr handle)
    {
        return handle != IntPtr.Zero && WaitForSingleObject(handle, 0) == WaitObject0;
    }

    private static void CopyFileAtomicSafe(string src, string dst)
    {
        if (!File.Exists(src)) return;
        string tmp = dst + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.Copy(src, tmp);
            File.Move(tmp, dst, overwrite: true);
        }
        finally
        {
            File.Delete(tmp);
        }
    }

    private static void ApplyRestrictedDirectoryAcl(string dirPath, string? ownerSid)
    {
        string sidArg = string.Empty;
        if (!string.IsNullOrWhiteSpace(ownerSid) && ValidSidRegex().IsMatch(ownerSid.Trim()))
        {
            sidArg = $" /grant:r \"*{ownerSid.Trim()}:(OI)(CI)M\"";
        }

        string icaclsExe = Path.Combine(Environment.SystemDirectory, "icacls.exe");
        var psi = new ProcessStartInfo
        {
            FileName = File.Exists(icaclsExe) ? icaclsExe : "icacls.exe",
            Arguments =
                $"\"{dirPath}\" /inheritance:r /grant:r \"*S-1-5-18:(OI)(CI)F\" /grant:r \"*S-1-5-32-544:(OI)(CI)F\"{sidArg}",
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden
        };
        using var proc = Process.Start(psi);
        if (proc == null || !proc.WaitForExit(5000) || proc.ExitCode != 0)
            throw new IOException("Could not restrict permissions on the service profile.");
    }

    private sealed class NativeHandleGuard(IntPtr handle) : IDisposable
    {
        private IntPtr _handle = handle;

        public void Dispose()
        {
            IntPtr h = Interlocked.Exchange(ref _handle, IntPtr.Zero);
            if (h != IntPtr.Zero)
            {
                CloseHandle(h);
            }
        }
    }
}
