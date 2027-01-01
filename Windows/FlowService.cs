using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using Microsoft.Win32.SafeHandles;

namespace Flow;

internal sealed class FlowService : ServiceBase
{
    internal const string Pipe = "cn.astation.FlowTun.v2";
    internal const PipeAccessRights ClientRights = PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize;
    readonly CancellationTokenSource shutdown = new();
    readonly SecurityIdentifier owner;
    Task? loop;

    public FlowService(string sid)
    {
        owner = new(sid);
        ServiceName = ServiceInstall.Name;
        CanShutdown = true;
        AutoLog = false;
    }

    protected override void OnStart(string[] args)
    {
        using var user = WindowsIdentity.GetCurrent();
        if (!user.IsSystem) throw new UnauthorizedAccessException();
        string parent = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!Path.IsPathFullyQualified(parent)) throw new IOException();
        string work = Path.Combine(parent, "cn.astation.FlowTun");
        var access = new DirectorySecurity();
        access.SetAccessRuleProtection(true, false);
        access.AddAccessRule(new FileSystemAccessRule(user.User!, FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        new DirectoryInfo(work).Create(access);
        Engine.RemoveStaleRuns(work);

        var acl = new PipeSecurity();
        acl.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
            PipeAccessRights.FullControl, AccessControlType.Deny));
        acl.AddAccessRule(new PipeAccessRule(user.User!, PipeAccessRights.FullControl, AccessControlType.Allow));
        acl.AddAccessRule(new PipeAccessRule(owner, ClientRights, AccessControlType.Allow));
        var server = NamedPipeServerStreamAcl.Create(Pipe, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, 65536, 65536, acl);
        loop = Task.Run(() => ListenAsync(server, work, shutdown.Token));
    }

    static async Task ListenAsync(NamedPipeServerStream pipe, string folder, CancellationToken stop)
    {
        using (pipe)
        while (!stop.IsCancellationRequested)
        {
            try
            {
                await pipe.WaitForConnectionAsync(stop);
                string core = Path.Combine(AppContext.BaseDirectory, "core");
                await using var host = new TunnelHost(new Engine(folder, Path.Combine(core, "mihomo.exe"),
                    Path.Combine(core, "rules")), true);
                while (!stop.IsCancellationRequested)
                {
                    using var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop);
                    deadline.CancelAfter(TimeSpan.FromSeconds(100));
                    Request request = await Wire.ReadAsync<Request>(pipe, deadline.Token);
                    Reply result;
                    try { result = await host.HandleAsync(request); }
                    catch (InvalidDataException e) { result = new(Error: e.Message); }
                    catch (Exception) { result = new(Error: "内核操作未完成，请检查订阅数据和 TUN 网卡。"); }
                    await Wire.WriteAsync(pipe, result, deadline.Token);
                    if (request.Action == "stop") break;
                }
            }
            catch (Exception) when (!stop.IsCancellationRequested) { /* EOF or malformed frame closes this session. */ }
            catch (OperationCanceledException) { break; }
            finally
            {
                try { pipe.Disconnect(); } catch (InvalidOperationException) { } catch (IOException) { }
            }
        }
    }

    protected override void OnStop()
    {
        shutdown.Cancel();
        try { loop?.Wait(TimeSpan.FromSeconds(8)); } catch (AggregateException) { }
    }
    protected override void OnShutdown() => OnStop();
}

internal sealed class TunnelClient : IDisposable
{
    readonly NamedPipeClientStream client = new(".", FlowService.Pipe, FlowService.ClientRights,
        PipeOptions.Asynchronous, TokenImpersonationLevel.Identification, HandleInheritability.None);
    readonly SemaphoreSlim gate = new(1);
    bool closed;
    public bool Alive => !closed && client.IsConnected;

    // Do not send any profile bytes until the pipe endpoint matches the running SCM service.
    [DllImport("kernel32.dll")]
    static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);
    [DllImport("advapi32.dll", ExactSpelling = true)]
    static extern nint OpenSCManagerW(nint machine, nint database, int access);
    [DllImport("advapi32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    static extern nint OpenServiceW(nint manager, string name, int access);
    [DllImport("advapi32.dll")]
    static extern bool QueryServiceStatusEx(nint service, int level, [Out] uint[] info, int length, out int needed);
    [DllImport("advapi32.dll")]
    static extern bool CloseServiceHandle(nint handle);

    bool Verified()
    {
        if (!GetNamedPipeServerProcessId(client.SafePipeHandle, out var pid) || pid == 0) return false;
        nint manager = OpenSCManagerW(0, 0, 1);
        if (manager == 0) return false;
        nint service = OpenServiceW(manager, ServiceInstall.Name, 4);
        try
        {
            uint[] status = new uint[9];
            return service != 0 && QueryServiceStatusEx(service, 0, status, 36, out _) && status[1] == 4 && status[7] == pid;
        }
        finally
        {
            if (service != 0) CloseServiceHandle(service);
            CloseServiceHandle(manager);
        }
    }

    async Task<Reply> CallAsync(Request command)
    {
        await gate.WaitAsync();
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(command.Action == "stop" ? 4 : 42));
            Reply result;
            try
            {
                await Wire.WriteAsync(client, command, timeout.Token);
                result = await Wire.ReadAsync<Reply>(client, timeout.Token);
            }
            catch { Dispose(); throw; }
            if (result.Error != null) throw new InvalidDataException(result.Error);
            return result;
        }
        finally { gate.Release(); }
    }

    public async Task<Library> StartAsync(Library state)
    {
        await client.ConnectAsync(8000);
        if (!Verified()) throw new InvalidDataException("无法验证 TUN 服务身份。");
        return (await ApplyAsync(state)).State;
    }

    public async Task<(Library State, Reply Reply)> ApplyAsync(Library state)
    {
        var reply = await CallAsync(new("apply", CorePlan.From(state)));
        return (reply.Apply(state), reply);
    }
    public Task SelectAsync(string name) => CallAsync(new("select", Value: name));
    public async Task<Dictionary<string,int>> TestAsync(string url) => (await CallAsync(new("test", Value: url))).Delays!;
    public async Task<Sample> CaptureAsync() => (await CallAsync(new("sample"))).Stats!;

    public async Task StopAsync()
    {
        try { if (Alive) await CallAsync(new("stop")); }
        catch (Exception) { /* Disconnecting the pipe also ends the remote core. */ }
        finally { Dispose(); }
    }
    public void Dispose() { if (closed) return; closed = true; client.Dispose(); }
}
