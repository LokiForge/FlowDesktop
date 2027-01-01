using Microsoft.Win32.SafeHandles;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.ServiceProcess;

namespace Flow;

internal static class ServiceInstall
{
    public const string Name = "FlowTun";
    const string Display = "Flow TUN (cn.astation.mihomo)";
    const string Binary = "FlowService.exe";
    const string Receipt = "FlowTun.install";
    const int QueryConfig = 1, Delete = 0x10000, OwnProcess = 0x10, AutoStart = 2;
    static readonly TimeSpan Timeout = TimeSpan.FromSeconds(30);
    static readonly SecurityIdentifier Admins = new(WellKnownSidType.BuiltinAdministratorsSid, null);
    static readonly Dictionary<string, string> Assets = new()
    {
        [@"core\mihomo.exe"] = "C9FD94DDD922BBF0151D046F3B3DB4F4BE02DA9F8BFC32CF288ACDE0CD507F27",
        [@"core\rules\cn-domain.mrs"] = "0B8C7C4D9773471991DD65737FDB16F3BF1BAF2512C8B764D4C235318F01B7C6",
        [@"core\rules\cn-ip.mrs"] = "FD433638FA52F50A68FAA91E2899899F51C02CF31BB300A4720E976E2873147D",
        [@"core\rules\private-domain.mrs"] = "DF452AB1BFB572F366F00001FA4525F16F137DC670AED2C60AF0100DC397D3EC",
        [@"core\rules\private-ip.mrs"] = "65027BEE3076EC49024935C0EB9E4B85A447687DB384D4B8D2763B6C2566EC1F"
    };

    static string Exe => Environment.ProcessPath ?? throw new IOException("无法定位 Flow.exe。");
    static string Root
    {
        get
        {
            string parent = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            if (!Path.IsPathFullyQualified(parent) || IsLink(parent)) throw new IOException("无法验证 Program Files 目录。");
            return Path.Combine(parent, "cn.astation.FlowTun");
        }
    }
    static string Command(string sid) => $"\"{Path.Combine(Root, Binary)}\" --service {sid}";
    static bool IsLink(string path) => (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0;
    static IOException Conflict() => new("同名服务或程序目录不属于当前用户的 Flow，或文件已被更改。操作已取消。");
    static Win32Exception NativeError() => new(Marshal.GetLastWin32Error());
    static string Digest(string path)
    {
        using var file = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(file));
    }

    public static bool Installed => Check(current: false);
    public static bool Current => Check(current: true);
    static bool Check(bool current)
    {
        try
        {
            using var user = WindowsIdentity.GetCurrent();
            string sid = user.User!.Value;
            using var manager = Manager(false);
            using var service = Find(manager, sid, false);
            if (service == null) return false;
            string installed = ReadReceipt(sid);
            if (!current) return true;
            using var ctrl = new ServiceController(Name);
            return ctrl.Status == ServiceControllerStatus.Running && Digest(Exe) == installed
                && Digest(Path.Combine(Root, Binary)) == installed
                && Assets.All(pair => Digest(Path.Combine(Root, pair.Key)) == pair.Value);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or Win32Exception
            or InvalidOperationException or System.Security.SecurityException) { return false; }
    }

    public static async Task ChangeAsync(bool install)
    {
        using var source = File.OpenRead(Exe); // Keep the approved package locked throughout the UAC request.
        var info = new ProcessStartInfo(Exe)
        {
            UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory,
            ArgumentList = { install ? "--install" : "--remove", Environment.ProcessId.ToString() }
        };
        try
        {
            using var process = Process.Start(info) ?? throw new IOException("无法请求管理员授权。");
            await process.WaitForExitAsync();
            if (process.ExitCode != 0) throw new IOException(install ? "未能安装 TUN 服务。" : "未能卸载 TUN 服务。");
        }
        catch (Win32Exception ex) when (ex.NativeErrorCode == 1223)
        {
            throw new IOException("已取消管理员授权。", ex);
        }
    }

    // A standard user may supply another account's credentials at the UAC prompt. Bind the
    // service to the initiating Flow process, never to a SID supplied on the command line.
    static string RequestingUser(bool install)
    {
        using var identity = WindowsIdentity.GetCurrent();
        string[] args = Environment.GetCommandLineArgs();
        if (!new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator)
            || args.Length != 3 || args[1] != (install ? "--install" : "--remove")
            || !int.TryParse(args[2], out int pid) || pid <= 0 || pid == Environment.ProcessId)
            throw new UnauthorizedAccessException("请从 Flow 的服务菜单请求管理员授权。");
        using var self = Process.GetCurrentProcess();
        using var caller = Process.GetProcessById(pid);
        using var process = OpenProcess(0x1000, false, pid); // PROCESS_QUERY_LIMITED_INFORMATION
        int length = 32768;
        char[] path = new char[length];
        if (process.IsInvalid || caller.SessionId != self.SessionId ||
            !QueryFullProcessImageNameW(process, 0, path, ref length)
            || !string.Equals(new string(path, 0, length), Exe, StringComparison.OrdinalIgnoreCase)
            || !OpenProcessToken(process, 8, out var token)) throw new UnauthorizedAccessException("无法验证请求安装的用户。");
        using (token)
        using (var user = new WindowsIdentity(token.DangerousGetHandle()))
            return user.User?.Value ?? throw new UnauthorizedAccessException("无法识别 Windows 账户。");
    }

    public static void Apply(bool install)
    {
        string sid = RequestingUser(install);
        using var gate = new FileStream(Root + ".lock", FileMode.CreateNew, FileAccess.ReadWrite,
            FileShare.None, 1, FileOptions.DeleteOnClose);
        using var manager = Manager(install);
        using var service = Find(manager, sid, !install);
        if (service == null)
        {
            if (Path.Exists(Root)) throw Conflict();
            if (!install) return;
        }
        else if (ReadReceipt(sid) != Digest(Path.Combine(Root, Binary))) throw Conflict();

        using var controller = new ServiceController(Name);
        string backup = Root + ".old-" + Guid.NewGuid().ToString("N");
        bool running = service != null && controller.Status != ServiceControllerStatus.Stopped;
        if (!install)
        {
            Stop(controller);
            try
            {
                MoveStoppedTree(backup);
                if (!DeleteService(service!))
                {
                    var error = NativeError();
                    Directory.Move(backup, Root);
                    throw error;
                }
            }
            catch
            {
                if (running && Directory.Exists(Root)) Start(controller);
                throw;
            }
            Clean(backup);
            return;
        }

        string stage = Root + ".new-" + Guid.NewGuid().ToString("N");
        CreateProtected(stage);
        try
        {
            Stage(stage, sid);
            VerifyTree(stage);
            if (running) Stop(controller);
            bool moved = false, replaced = false;
            ScHandle? created = null;
            try
            {
                if (service != null)
                {
                    MoveStoppedTree(backup);
                    moved = true;
                }
                Directory.Move(stage, Root);
                replaced = true;
                if (service == null)
                {
                    created = CreateServiceW(manager, Name, Display, Delete | QueryConfig, OwnProcess, AutoStart,
                        1, Command(sid), 0, 0, 0, 0, 0);
                    if (created.IsInvalid) throw NativeError();
                }
                Start(controller);
            }
            catch
            {
                if (replaced && (service != null || created is { IsInvalid: false }))
                {
                    Stop(controller);
                    if (created != null && !DeleteService(created)) throw NativeError();
                }
                if (replaced) MoveStoppedTree(stage);
                if (moved) Directory.Move(backup, Root);
                if (running) Start(controller);
                throw;
            }
            finally { created?.Dispose(); }
            if (moved) Clean(backup);
        }
        finally { if (Directory.Exists(stage)) Clean(stage); }
    }

    static void MoveStoppedTree(string destination)
    {
        // SCM can report STOPPED a moment before the process releases its executable.
        for (int attempt = 0; ; attempt++)
        {
            try { Directory.Move(Root, destination); return; }
            catch (Exception ex) when (attempt < 20 && ex is IOException or UnauthorizedAccessException)
            {
                Thread.Sleep(100);
            }
        }
    }

    static void Stop(ServiceController service)
    {
        service.Refresh();
        var timer = Stopwatch.StartNew();
        while (service.Status == ServiceControllerStatus.StartPending && timer.Elapsed < Timeout)
        {
            Thread.Sleep(100);
            service.Refresh();
        }
        if (service.Status != ServiceControllerStatus.Stopped && service.Status != ServiceControllerStatus.StopPending)
            service.Stop(false); // Never stop unrelated dependent services.
        service.WaitForStatus(ServiceControllerStatus.Stopped, Timeout);
    }
    static void Start(ServiceController service)
    {
        service.Start();
        service.WaitForStatus(ServiceControllerStatus.Running, Timeout);
    }

    // Create a fresh tree in Program Files. Never copy source ACLs or run a binary from a user directory.
    static void CreateProtected(string stage)
    {
        var acl = new DirectorySecurity();
        acl.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)");
        new DirectoryInfo(stage).Create(acl);
    }

    static void Stage(string folder, string sid)
    {
        Directory.CreateDirectory(Path.Combine(folder, @"core\rules"));
        static string Copy(string source, string dest, string? expected = null)
        {
            if (IsLink(source)) throw new IOException("安装文件不能是链接。");
            using var input = File.OpenRead(source);
            string hash = Convert.ToHexString(SHA256.HashData(input));
            if (expected != null && hash != expected)
                throw new IOException("内核或规则文件校验失败，请重新解压完整的 Flow 压缩包。");
            input.Position = 0;
            using (var output = new FileStream(dest, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                input.CopyTo(output);
            if (Digest(dest) != hash) throw new IOException("文件复制后校验失败。");
            return hash;
        }
        string digest = Copy(Exe, Path.Combine(folder, Binary));
        foreach (var (path, expected) in Assets)
            Copy(Path.Combine(AppContext.BaseDirectory, path), Path.Combine(folder, path), expected);
        File.WriteAllText(Path.Combine(folder, Receipt), $"{Display}\n{sid}\n{digest}");
        // Even a non-elevated token of the installing account must not own a SYSTEM binary's DACL.
        foreach (string path in new[] { "core", @"core\rules" })
        {
            var owner = new DirectorySecurity();
            owner.SetOwner(Admins);
            new DirectoryInfo(Path.Combine(folder, path)).SetAccessControl(owner);
        }
        foreach (string path in Assets.Keys.Append(Binary).Append(Receipt))
        {
            var owner = new FileSecurity();
            owner.SetOwner(Admins);
            new FileInfo(Path.Combine(folder, path)).SetAccessControl(owner);
        }
    }

    // Refuse junctions, unknown contents and user-writable files before moving or deleting a tree.
    static void VerifyTree(string folder)
    {
        static void VerifyAcl(FileSystemSecurity acl)
        {
            if (!Admins.Equals(acl.GetOwner(typeof(SecurityIdentifier)))) throw Conflict();
            var rules = acl.GetAccessRules(true, true, typeof(SecurityIdentifier));
            if (rules.Count == 0) throw Conflict();
            foreach (FileSystemAccessRule rule in rules)
            {
                var sid = (SecurityIdentifier)rule.IdentityReference;
                if (rule.AccessControlType != AccessControlType.Allow || sid.Equals(Admins)
                    || sid.IsWellKnown(WellKnownSidType.LocalSystemSid)) continue;
                if ((rule.FileSystemRights & ~(FileSystemRights.ReadAndExecute | FileSystemRights.Synchronize)) != 0)
                    throw Conflict();
            }
        }
        var dirs = new[] { "", "core", @"core\rules" };
        var allowed = Assets.Keys.Append(Binary).Append(Receipt).ToHashSet(StringComparer.OrdinalIgnoreCase);
        foreach (var relative in dirs)
        {
            var dir = new DirectoryInfo(Path.Combine(folder, relative));
            if (IsLink(dir.FullName)) throw Conflict();
            var acl = dir.GetAccessControl();
            if (relative == "" && !acl.AreAccessRulesProtected) throw Conflict();
            VerifyAcl(acl);
            foreach (var child in dir.EnumerateFileSystemInfos())
            {
                string path = Path.Combine(relative, child.Name);
                if (IsLink(child.FullName)) throw Conflict();
                if (child is FileInfo file && allowed.Contains(path)) VerifyAcl(file.GetAccessControl());
                else if (child is not DirectoryInfo || !dirs.Contains(path)) throw Conflict();
            }
        }
    }

    static string ReadReceipt(string sid)
    {
        VerifyTree(Root);
        string path = Path.Combine(Root, Receipt);
        if (!File.Exists(Path.Combine(Root, Binary)) || new FileInfo(path).Length > 512) throw Conflict();
        var receipt = File.ReadAllLines(path);
        if (receipt.Length != 3 || receipt[0] != Display || receipt[1] != sid || receipt[2].Length != 64
            || !receipt[2].All(char.IsAsciiHexDigit)) throw Conflict();
        return receipt[2];
    }

    static void Clean(string folder)
    {
        if (IsLink(folder)) throw Conflict();
        string core = Path.Combine(folder, "core"), rules = Path.Combine(core, "rules");
        if (Directory.Exists(core) && IsLink(core) || Directory.Exists(rules) && IsLink(rules)) throw Conflict();
        foreach (string file in Assets.Keys.Append(Binary).Append(Receipt)) File.Delete(Path.Combine(folder, file));
        if (Directory.Exists(rules)) Directory.Delete(rules);
        if (Directory.Exists(core)) Directory.Delete(core);
        Directory.Delete(folder);
    }

    static ScHandle Manager(bool creating)
    {
        var manager = OpenSCManagerW(0, 0, creating ? 3 : 1); // SC_MANAGER_CONNECT, plus CREATE_SERVICE for install.
        if (manager.IsInvalid) throw NativeError();
        return manager;
    }

    static ScHandle? Find(ScHandle manager, string sid, bool removing)
    {
        var service = OpenServiceW(manager, Name, QueryConfig | (removing ? Delete : 0));
        if (service.IsInvalid)
        {
            if (Marshal.GetLastWin32Error() == 1060) return null;
            throw NativeError();
        }
        nint buffer = Marshal.AllocHGlobal(8192); // QUERY_SERVICE_CONFIGW is limited to 8 KiB.
        try
        {
            if (!QueryServiceConfigW(service, buffer, 8192, out _)) throw NativeError();
            var config = Marshal.PtrToStructure<ServiceConfig>(buffer);
            if (config.Type != OwnProcess || config.Start != AutoStart
                || Marshal.PtrToStringUni(config.DisplayName) != Display
                || !string.Equals(Marshal.PtrToStringUni(config.Account), "LocalSystem", StringComparison.OrdinalIgnoreCase)
                || !string.Equals(Marshal.PtrToStringUni(config.CommandLine), Command(sid), StringComparison.OrdinalIgnoreCase))
                throw Conflict();
            return service;
        }
        catch { service.Dispose(); throw; }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ServiceConfig
    {
        public int Type, Start, Error;
        public nint CommandLine, Group;
        public int Tag;
        public nint Dependencies, Account, DisplayName;
    }
    sealed class ScHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        public ScHandle() : base(true) { }
        protected override bool ReleaseHandle() => CloseServiceHandle(handle);
    }

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    static extern ScHandle OpenSCManagerW(nint machine, nint database, int access);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern ScHandle OpenServiceW(ScHandle manager, string name, int access);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern ScHandle CreateServiceW(ScHandle manager, string name, string displayName, int access, int type,
        int start, int error, string command, nint group, nint tag, nint dependencies, nint account, nint password);
    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    static extern bool QueryServiceConfigW(ScHandle service, nint buffer, int length, out int required);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool DeleteService(ScHandle service);
    [DllImport("advapi32.dll")]
    static extern bool CloseServiceHandle(nint handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern SafeProcessHandle OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, int flags, [Out] char[] path, ref int length);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(SafeProcessHandle process, int access, out SafeAccessTokenHandle token);
}
