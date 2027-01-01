using Microsoft.Win32;
using System.Runtime.InteropServices;
using System.Security;

namespace Flow;

internal static class WindowsIntegration
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunName = "Flow (cn.astation.mihomo)";
    private static string Executable => Environment.ProcessPath ?? throw new IOException("无法定位 Flow.exe。");
    private static string LoginCommand => $"\"{Executable}\" --login";

    public static bool LoginEnabled
    {
        get
        {
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(RunKey);
                return key?.GetValue(RunName, null, RegistryValueOptions.DoNotExpandEnvironmentNames) is string command
                    && string.Equals(command, LoginCommand, StringComparison.OrdinalIgnoreCase);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SecurityException)
            {
                return false;
            }
        }
    }

    // Called only when the user explicitly changes the setting. Never register at app startup.
    public static void SetLogin(bool enabled)
    {
        if (enabled && LoginCommand.Length > 260)
            throw new IOException("启动路径太长，请将 Flow 移至较短的路径后重试。");
        try
        {
            if (enabled)
            {
                using var key = Registry.CurrentUser.CreateSubKey(RunKey, writable: true);
                key.SetValue(RunName, LoginCommand, RegistryValueKind.String);
            }
            else
            {
                using var key = Registry.CurrentUser.OpenSubKey(RunKey, writable: true);
                key?.DeleteValue(RunName, throwOnMissingValue: false);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SecurityException)
        {
            throw new IOException("无法更改当前用户的登录启动项，请检查权限或系统策略。", ex);
        }
    }

    public static bool SystemProxyActive
    {
        get
        {
            CurrentUserProxyConfig config;
            try
            {
                if (!WinHttpGetIEProxyConfigForCurrentUser(out config)) return false;
            }
            catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException)
            {
                return false;
            }
            try
            {
                // Do not fetch a PAC script or treat the default auto-discovery checkbox as an active proxy.
                return HasText(config.Proxy) || HasText(config.AutoConfigUrl);
            }
            finally
            {
                if (config.AutoConfigUrl != 0) GlobalFree(config.AutoConfigUrl);
                if (config.Proxy != 0) GlobalFree(config.Proxy);
                if (config.ProxyBypass != 0) GlobalFree(config.ProxyBypass);
            }
        }
    }

    private static bool HasText(nint value) => value != 0 && Marshal.ReadInt16(value) != 0;

    [StructLayout(LayoutKind.Sequential)]
    private struct CurrentUserProxyConfig
    {
        public int AutoDetect;
        public nint AutoConfigUrl;
        public nint Proxy;
        public nint ProxyBypass;
    }

    [DllImport("winhttp.dll"), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WinHttpGetIEProxyConfigForCurrentUser(out CurrentUserProxyConfig config);

    [DllImport("kernel32.dll"), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern nint GlobalFree(nint value);
}
