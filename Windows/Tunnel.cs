using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Flow;

// A profile sent to the service contains only node payloads, the active rules and the selection.
// No subscription URLs, executable paths, command lines or writable paths cross this interface.
internal sealed record CorePlan(byte[][] Sources, Page Page, string Selection)
{
    public static CorePlan From(Library state) => new(state.Entries.Select(e => e.Data).ToArray(), state.Page, state.Selection);
    public Library ToLibrary()
    {
        if (Sources.Length is < 1 or > 32 || Sources.Sum(s => (long)s.Length) > 20 * 1024 * 1024 ||
            Sources.Any(s => s.Length is 0 or > 8 * 1024 * 1024)) throw new InvalidDataException("订阅数据大小无效。");
        return new Library
        {
            Entries = Sources.Select(b => new Entry(new Feed("", ""), b, default)).ToList(),
            Pages = [Page], ActivePage = Page.Name, Selection = Selection
        };
    }
}

internal sealed record Request(string Action, CorePlan? Plan = null, string? Value = null);
internal sealed record Reply(string? Error = null, List<string>? Nodes = null, string? Selection = null,
    int[]? Counts = null, Dictionary<string, int>? Delays = null, Sample? Stats = null,
    int? ClosedConnections = null, string? ConnectionWarning = null)
{
    public Library Apply(Library state)
    {
        if (Counts?.Length != state.Entries.Count || Nodes == null || Selection == null || !Nodes.Contains(Selection))
            throw new InvalidDataException("后台服务返回了无效的节点列表。");
        return state with
        {
            Entries = state.Entries.Select((entry, i) => entry with { Count = Counts[i] }).ToList(),
            Nodes = Nodes, Selection = Selection
        };
    }
}

internal static class Wire
{
    const int Limit = 34 * 1024 * 1024;
    static readonly JsonSerializerOptions Options = new()
    {
        MaxDepth = 16, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public static async Task<T> ReadAsync<T>(Stream stream, CancellationToken token)
    {
        byte[] length = new byte[4];
        await stream.ReadExactlyAsync(length, token);
        int n = BinaryPrimitives.ReadInt32LittleEndian(length);
        if (n <= 0 || n > Limit) throw new InvalidDataException("后台服务消息大小无效。");
        byte[] data = new byte[n];
        await stream.ReadExactlyAsync(data, token);
        return JsonSerializer.Deserialize<T>(data, Options) ?? throw new InvalidDataException();
    }

    public static async Task WriteAsync<T>(Stream stream, T value, CancellationToken token)
    {
        byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(value, Options);
        if (bytes.Length > Limit) throw new InvalidDataException("后台服务消息过大。");
        byte[] length = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(length, bytes.Length);
        await stream.WriteAsync(length, token);
        await stream.WriteAsync(bytes, token);
    }
}

// Each pipe connection owns exactly one core. An EOF releases the adapter even if the GUI crashed.
internal sealed class TunnelHost(Engine core, bool tun) : IAsyncDisposable
{
    Library? state;

    public async Task<Reply> HandleAsync(Request command)
    {
        switch (command.Action)
        {
            case "apply" when command.Plan != null:
                Library draft = command.Plan.ToLibrary();
                state = state == null ? await core.StartAsync(draft, tun) : await core.ReloadAsync(draft, state);
                return new(Nodes: state.Nodes, Selection: state.Selection, Counts: state.Entries.Select(e => e.Count).ToArray(),
                    ClosedConnections: core.ClosedConnections, ConnectionWarning: core.ConnectionWarning);
            case "select" when state != null && command.Value is string node && state.Nodes.Contains(node):
                await core.SelectAsync(node);
                state = state with { Selection = node };
                return new();
            case "test" when state != null && command.Value is string url:
                return new(Delays: await core.TestAsync(Links.Normalize(url)));
            case "sample" when state != null && core.Alive:
                return new(Stats: await core.CaptureAsync());
            case "stop":
                await core.StopAsync();
                return new();
            default:
                throw new InvalidDataException("后台服务请求无效，或内核已停止。");
        }
    }

    public async ValueTask DisposeAsync() => await core.StopAsync();
}
