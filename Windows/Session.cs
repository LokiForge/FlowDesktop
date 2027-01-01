namespace Flow;

// Invoked on the UI thread, one mutation at a time.
internal sealed class Session(Library library) : IDisposable
{
    public Library State { get; private set; } = library;
    public TunnelClient? Connected { get; private set; }
    public Dictionary<string, int>? Delays { get; private set; }
    public DateTimeOffset RetryAfter { get; private set; }

    static Engine NewCore() => new(Storage.Root, Path.Combine(AppContext.BaseDirectory, "core", "mihomo.exe"),
        Path.Combine(AppContext.BaseDirectory, "core", "rules"));

    void Commit(Library next)
    {
        Storage.Save(next);
        State = next;
    }

    public async Task ConnectAsync()
    {
        if (Connected != null || State.Entries.Count == 0) return;
        var core = new TunnelClient();
        try
        {
            var validated = await core.StartAsync(State);
            if (validated.Selection != State.Selection || !validated.Nodes.SequenceEqual(State.Nodes)) Commit(validated);
            Connected = core;
        }
        catch { await core.StopAsync(); throw; }
    }

    public async Task DisconnectAsync()
    {
        var previous = Connected;
        Connected = null;
        if (previous != null) await previous.StopAsync();
    }

    public async Task SelectAsync(string name)
    {
        if (State.Selection == name || !State.Nodes.Contains(name)) return;
        if (Connected != null) await Connected.SelectAsync(name);
        try { Commit(State with { Selection = name }); }
        catch
        {
            if (Connected != null)
            {
                try { await Connected.SelectAsync(State.Selection); }
                catch { await DisconnectAsync(); }
            }
            throw;
        }
    }

    async Task<Reply?> ApplyAsync(Library next)
    {
        Reply? reply = null;
        if (Connected != null) (next, reply) = await Connected.ApplyAsync(next);
        try { Commit(next); }
        catch
        {
            if (Connected != null)
            {
                try { await Connected.ApplyAsync(State); }
                catch { await DisconnectAsync(); }
            }
            throw;
        }
        return reply;
    }

    public async Task<(bool Changed, Reply? Reply)> EditAsync(Library next)
    {
        if (State.Page.Mode == next.Page.Mode && State.Page.Rules.SequenceEqual(next.Page.Rules) &&
            State.Selection == next.Selection)
        {
            Commit(next);
            return (false, null);
        }
        return (true, await ApplyAsync(next));
    }

    public async Task SaveFeedsAsync(List<Feed> items, HashSet<string> refresh, int hours, CancellationToken token)
    {
        var draft = State with { Hours = hours };
        if (refresh.Count == 0 && State.Entries.Select(e => e.Feed).SequenceEqual(items))
        {
            Commit(draft);
            return;
        }
        if (items.Count == 0)
        {
            Commit(draft with { Entries = [], Nodes = [], Selection = "" });
            await DisconnectAsync();
        }
        else
        {
            draft = await draft.UpdateAsync(items, refresh, token);
            // Check all providers in isolation before touching an active tunnel.
            using (var check = NewCore()) draft = await check.StartAsync(draft, false);
            token.ThrowIfCancellationRequested();
            await ApplyAsync(draft);
        }
        Delays = null;
        RetryAfter = DateTimeOffset.MinValue;
    }

    public HashSet<string> DueFeeds()
    {
        var now = DateTimeOffset.UtcNow;
        if (State.Hours == 0 || now < RetryAfter) return [];
        return State.Entries.Where(e => e.Updated.AddHours(State.Hours) <= now).Select(e => e.Feed.Url).ToHashSet();
    }

    public Task AutoRefreshAsync(HashSet<string> due, CancellationToken token)
    {
        RetryAfter = DateTimeOffset.UtcNow.AddMinutes(15);
        return SaveFeedsAsync(State.Entries.Select(e => e.Feed).ToList(), due, State.Hours, token);
    }

    public void ChangeLinks(Library next)
    {
        bool changed = next.TestUrl != State.TestUrl;
        Commit(next);
        if (changed) Delays = null;
    }

    public async Task TestAsync()
    {
        if (Connected != null) Delays = await Connected.TestAsync(State.TestUrl);
        else
        {
            using var offline = NewCore();
            await offline.StartAsync(State, false);
            Delays = await offline.TestAsync(State.TestUrl);
        }
        Delays = State.Nodes.ToDictionary(name => name, name => Delays.GetValueOrDefault(name));
    }

    public void Dispose() => Connected?.Dispose();
}
