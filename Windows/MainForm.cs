using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;
using System.Text;
using System.Text.Json;
using System.Diagnostics;
using System.Security.Cryptography;

namespace Flow;

internal sealed partial class MainForm : Form
{
    const string Origin = "https://flow.invalid/";
    static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    readonly WebView2 browser = new() { Dock = DockStyle.Fill, AllowExternalDrop = false };
    readonly NotifyIcon tray = new();
    readonly ToolStripMenuItem traySwitch = new(), update = new("更新订阅"), node = new(), rule = new();
    readonly Session session;
    readonly AgentFiles files = new(Storage.Root);
    readonly Journal journal = new(Path.Combine(Storage.Root, "Agent"));
    readonly System.Windows.Forms.Timer timer = new() { Interval = 1000 };
    readonly CancellationTokenSource shutdown = new();
    readonly bool fromLogin;
    bool ready, closing, busy, ticking, failed, installed, current, paused, offered, proxy, logsVisible;
    long logVersion = -1;
    string message = "就绪";
    DateTimeOffset retry;
    Sample? previous;
    int misses;
    Library State => session.State;
    bool Online => session.Connected?.Alive == true;
    string Status => Online ? "TUN 已连接" : State.Nodes.Count == 0 ? "等待订阅" :
        !installed ? "TUN 待授权" : !current ? "TUN 待更新" : paused ? "TUN 已断开" :
        retry > DateTimeOffset.UtcNow && !busy ? "TUN 等待重试" : "TUN 连接中";

    public MainForm(Session session, bool login)
    {
        this.session = session;
        fromLogin = login;
        Text = "Flow";
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath) ?? SystemIcons.Application;
        StartPosition = FormStartPosition.CenterScreen;
        AutoScaleDimensions = new SizeF(96,96);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(684, 564);
        MinimumSize = new Size(646, 462);
        Controls.Add(browser);
        var menu = new ContextMenuStrip();
        menu.Items.Add("打开 Flow", null, (_, _) => ShowWindow());
        menu.Items.Add(update);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.AddRange(new ToolStripItem[] { traySwitch, node, rule });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("退出 Flow", null, async (_, _) => await QuitAsync());
        update.Click += async (_, _) => await ExecuteAsync(new("updateAll"));
        traySwitch.Click += async (_, _) => await ExecuteAsync(new("toggle"));
        tray.Icon = Icon;
        tray.Text = "Flow";
        tray.ContextMenuStrip = menu;
        tray.DoubleClick += (_, _) => ShowWindow();
        FormClosing += (_, e) =>
        {
            if (e.CloseReason == CloseReason.UserClosing && !closing) { e.Cancel = true; Hide(); }
        };
        Shown += async (_, _) => await StartAsync();
        timer.Tick += async (_, _) => await TickAsync();
    }

    void ShowWindow()
    {
        Show();
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        Activate();
        browser.Focus();
    }

    static string Resource(string name)
    {
        using var stream = typeof(MainForm).Assembly.GetManifestResourceStream(name) ?? throw new FileNotFoundException(name);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }

    async Task StartAsync()
    {
        try
        {
            installed = ServiceInstall.Installed;
            current = installed && await Task.Run(() => ServiceInstall.Current);
            proxy = WindowsIntegration.SystemProxyActive;
            tray.Visible = true;
            if (fromLogin && current && State.Nodes.Count > 0) Hide();
            var env = await CoreWebView2Environment.CreateAsync(null, Path.Combine(Storage.Root, "WebView"));
            await browser.EnsureCoreWebView2Async(env);
            var web = browser.CoreWebView2;
            var settings = web.Settings;
            settings.AreDefaultContextMenusEnabled = settings.AreDevToolsEnabled = settings.AreHostObjectsAllowed = false;
            settings.IsZoomControlEnabled = settings.IsStatusBarEnabled = settings.AreBrowserAcceleratorKeysEnabled = false;
            settings.IsGeneralAutofillEnabled = settings.IsPasswordAutosaveEnabled = false;
            web.NewWindowRequested += (_, e) => e.Handled = true;
            web.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
            web.NavigationStarting += (_, e) => e.Cancel = e.Uri != Origin;
            web.FrameNavigationStarting += (_, e) => e.Cancel = true;
            web.DownloadStarting += (_, e) => e.Cancel = true;
            string nonce = Convert.ToHexString(RandomNumberGenerator.GetBytes(18));
            byte[] html = Encoding.UTF8.GetBytes(Resource("index.html").Replace("/*STYLE*/", Resource("flow.css"))
                .Replace("/*SCRIPT*/", Resource("flow.js")).Replace("FLOWNONCE", nonce));
            web.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
            web.WebResourceRequested += (_, e) =>
            {
                bool local = e.Request.Uri == Origin && e.ResourceContext == CoreWebView2WebResourceContext.Document;
                e.Response = env.CreateWebResourceResponse(new MemoryStream(local ? html : []), local ? 200 : 403,
                    local ? "OK" : "Blocked", "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store");
            };
            web.WebMessageReceived += (_, e) =>
            {
                if (e.Source != Origin || closing) return;
                string data = e.WebMessageAsJson;
                if (data.Length > 64000) return;
                Command? cmd;
                try { cmd = JsonSerializer.Deserialize<Command>(data, Json); }
                catch (JsonException) { return; }
                if (cmd != null) BeginInvoke(async () => await ReceiveAsync(cmd));
            };
            web.ProcessFailed += (_, e) =>
            {
                if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited && !closing)
                { ready = false; web.Reload(); }
            };
            journal.Record("Flow 已启动");
            Publish();
            web.Navigate(Origin);
        }
        catch (Exception e)
        {
            MessageBox.Show(e is WebView2RuntimeNotFoundException
                ? "请先安装 Microsoft Edge WebView2 运行时，安装地址见 README.txt。"
                : "无法初始化 Flow，请检查 WebView2 运行时和本地目录权限。", "Flow", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            await QuitAsync();
        }
    }

    void Post(object obj)
    {
        if (!ready || closing || browser.CoreWebView2?.Source != Origin) return;
        browser.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(obj, Json));
    }

    void Render()
    {
        if (closing) return;
        tray.Text = "Flow · " + Status;
        traySwitch.Text = Status + (Online ? " · 断开" : " · 连接");
        traySwitch.Enabled = !busy && ready && State.Nodes.Count > 0;
        update.Enabled = !busy && ready && State.Entries.Count > 0;
        node.Text = State.Selection == "" ? "未选择节点" : State.Selection.Replace("&","&&");
        rule.Text = "当前规则 · " + State.ActivePage.Replace("&","&&");
        Post(new
        {
            kind = "state", result, busy, message, failed, installed, current, proxy, online = Online, status = Status,
            login = WindowsIntegration.LoginEnabled, State.Nodes, State.Selection, State.ActivePage, State.Pages,
            State.Hours, State.TestUrl, links = Links.All(State), delays = session.Delays,
            feeds = State.Entries.Select(e => new { e.Feed.Name, e.Count, updated = e.Updated.ToLocalTime().ToString("MM-dd HH:mm") })
        });
        SendLogs();
    }

    void SendLogs()
    {
        if (!logsVisible || logVersion == journal.Version) return;
        Post(new { kind = "logs", rows = journal.Rows });
        logVersion = journal.Version;
    }

    void Publish()
    {
        try { files.Publish(State, session.Delays); files.Status(State, Online); }
        catch (Exception) { Failure("无法更新 Agent 文件，请检查数据目录及配置文件。"); }
    }

    void Failure(string reason)
    {
        failed = true;
        message = reason;
        journal.Record(message, true);
    }

    async Task ReadEditAsync()
    {
        try
        {
            var edit = files.Pending(State);
            if (edit == null) return;
            busy = true;
            try
            {
                result = "";
                message = "正在应用文件配置…";
                Render();
                var (changed, reply) = await session.EditAsync(edit.Library);
                files.Accept(edit);
                failed = false;
                message = !changed ? "文件配置已保存，当前分流未改变" :
                    !Online ? "文件配置已保存，连接时生效" : RoutingMessage("文件配置已生效", reply);
                journal.Record(message);
                Publish();
            }
            finally { busy = false; }
            Render();
        }
        catch (Exception e)
        {
            files.Reject(e);
            try { files.Status(State, Online); } catch { }
            Failure(e is InvalidDataException ? e.Message : "文件配置未应用，请检查 Agent 目录。");
            Render();
        }
    }

    async Task TickAsync()
    {
        if (closing || ticking || !ready) return;
        ticking = true;
        try
        {
            if (!busy && Enabled) await ReadEditAsync();
            if (closing) return;
            bool latest = WindowsIntegration.SystemProxyActive;
            if (proxy != latest) { proxy = latest; Post(new { kind = "proxy", proxy }); }
            if (session.Connected is { } core)
            {
                try
                {
                    if (!core.Alive || !Engine.AdapterUp()) throw new IOException();
                    var sample = await core.CaptureAsync();
                    if (core != session.Connected || closing) return;
                    journal.Ingest(sample);
                    misses = 0;
                    double dt = previous == null ? 0 : (sample.Timestamp - previous.Timestamp).TotalSeconds;
                    long Speed(long value, long? last) => dt > 0.05 ? Math.Max(0, (long)((value - (last ?? value)) / dt)) : 0;
                    Post(new { kind = "speed", up = Speed(sample.Up, previous?.Up), down = Speed(sample.Down, previous?.Down) });
                    previous = sample;
                    SendLogs();
                }
                catch (Exception) when (!closing)
                {
                    if (core != session.Connected || busy || (core.Alive && ++misses < 3)) return;
                    await session.DisconnectAsync();
                    previous = null;
                    Failure("TUN 连接中断");
                    Publish();
                    Render();
                }
            }
            if (busy || closing || !Enabled) return;
            if (current && !paused && State.Nodes.Count > 0 && session.Connected == null && DateTimeOffset.UtcNow >= retry)
                await ExecuteAsync(new("connect"));
            else if (!offered && !current && State.Nodes.Count > 0 && Visible)
            {
                offered = true;
                await ExecuteAsync(new("install"));
            }
            else if (session.DueFeeds() is { Count: > 0 } due)
                _ = RunAsync("正在更新订阅…", async () => { await session.AutoRefreshAsync(due, shutdown.Token); return "订阅已更新"; });
        }
        catch (Exception) when (closing) { }
        catch (Exception) { Failure("无法更新连接状态，请检查后台服务。"); Render(); }
        finally { ticking = false; if (closing && !busy) await FinishQuitAsync(); }
    }

    Task QuitAsync()
    {
        if (closing) return Task.CompletedTask;
        closing = true;
        timer.Stop();
        shutdown.Cancel();
        tray.Visible = false;
        Hide();
        return busy || ticking ? Task.CompletedTask : FinishQuitAsync();
    }

    bool finishing;
    async Task FinishQuitAsync()
    {
        if (finishing) return;
        finishing = true;
        await session.DisconnectAsync();
        journal.Record("Flow 退出");
        try { files.Status(State, false, false); } catch { }
        Close();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            timer.Dispose();
            tray.ContextMenuStrip?.Dispose();
            tray.Dispose();
            shutdown.Dispose();
        }
        base.Dispose(disposing);
    }
}
