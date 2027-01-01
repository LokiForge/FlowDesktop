using System.Net.Http;

namespace Flow;

internal sealed partial class MainForm
{
    string result = "";
    sealed record Command(string Action, string Value = "", string Input = "", string Page = "", string Decision = "",
        int Index = -1, string Agent = "");

    async Task ReceiveAsync(Command cmd)
    {
        if (closing) return;
        if (cmd.Action == "ready")
        {
            ready = true;
            Render();
            timer.Start();
            await TickAsync();
            return;
        }
        if (cmd.Action == "logs")
        {
            logsVisible = cmd.Value == "show";
            logVersion = -1;
            SendLogs();
            return;
        }
        if (cmd.Action == "copy")
        {
            var row = journal.Rows.FirstOrDefault(row => row.Id == cmd.Value);
            if (!string.IsNullOrEmpty(row?.Target))
            {
                try { Clipboard.SetText(row.Target); Post(new { kind = "copied", id = row.Id }); }
                catch (System.Runtime.InteropServices.ExternalException) { }
            }
            return;
        }
        if (cmd.Action == "quit") { await QuitAsync(); return; }
        await ExecuteAsync(cmd);
    }

    bool Confirm(string title, string detail) => MessageBox.Show(this, detail, title, MessageBoxButtons.YesNo,
        MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.Yes;

    Task ExecuteAsync(Command cmd)
    {
        if (busy || closing || !Enabled) return Task.CompletedTask;
        if (cmd.Action == "toggle")
        {
            if (State.Nodes.Count == 0) { Post(new { kind = "feeds" }); return Task.CompletedTask; }
            cmd = cmd with { Action = Online ? "disconnect" : current ? "connect" : "install" };
        }
        if (cmd.Action is "install" or "uninstall" && !Visible) ShowWindow();
        if (cmd.Action == "install")
        {
            offered = true;
            if (!Confirm(installed ? "更新 TUN 服务？" : "安装 TUN 服务并连接？",
                "需要管理员授权。服务将随 Windows 启动，仅在 Flow 运行时连接。退出 Flow 时停止隧道。" +
                (proxy ? "\n系统代理仍在运行，建议先关闭其他客户端的代理。" : ""))) return Task.CompletedTask;
        }
        if (cmd.Action == "uninstall" && !Confirm("卸载 TUN 服务？",
            "将断开连接并关闭登录启动，保留订阅和规则。")) return Task.CompletedTask;

        string text = cmd.Action switch
        {
            "connect" => "正在连接 TUN…", "disconnect" => "正在断开…",
            "install" => "正在安装后台服务…", "uninstall" => "正在卸载后台服务…",
            "select" => "正在切换节点…", "test" => "正在测试延迟…",
            "activatePage" => "正在切换规则…",
            "saveRule" => cmd.Decision == "proxy" ? "正在设为代理…" : "正在设为直连…",
            "removeRule" => "正在移除规则…",
            "feedAdd" or "feedImport" or "feedUpdate" or "updateAll" => "正在更新订阅…",
            "feedRemove" => "正在移除订阅…", "clear" => "正在清空日志…",
            _ => "正在保存…"
        };
        result = cmd.Action;
        return RunAsync(text, () => HandleAsync(cmd));
    }

    async Task RunAsync(string title, Func<Task<string>> action)
    {
        if (busy || closing) return;
        busy = true;
        failed = false;
        message = title;
        Render();
        try
        {
            message = await action();
            if (message != "日志已清空") journal.Record(message);
        }
        catch (Exception e)
        {
            Failure(e switch
            {
                InvalidDataException => e.Message,
                TimeoutException or OperationCanceledException => "操作超时，请稍后重试。",
                HttpRequestException => "无法访问内核，请检查节点和订阅。",
                UnauthorizedAccessException => "无法访问本地文件或服务，请检查权限。",
                FileNotFoundException or DirectoryNotFoundException => "缺少运行文件，请完整解压 Flow 压缩包。",
                IOException when e.Message.StartsWith("无法连接订阅服务器") || e.Message.Contains("管理员授权") ||
                    e.Message.StartsWith("未能安装") || e.Message.StartsWith("未能卸载") => e.Message,
                IOException => "无法访问后台服务或本地数据，请检查服务和目录权限。",
                _ => "操作未完成，请检查配置并重试。"
            });
        }
        finally
        {
            if (session.Connected is { Alive: false }) await session.DisconnectAsync();
            if (!Online) { previous = null; misses = 0; }
            busy = false;
            Publish();
            Render();
            if (closing && !ticking) await FinishQuitAsync();
        }
    }

    static string RoutingMessage(string text, Reply? reply)
    {
        if (reply?.ConnectionWarning is { Length: > 0 } warning) return $"规则已生效 · {warning}";
        return reply?.ClosedConnections is > 0 ? $"{text} · 已关闭 {reply.ClosedConnections} 条旧连接" : text;
    }

    async Task<string> HandleAsync(Command c)
    {
        switch (c.Action)
        {
            case "install":
            case "uninstall":
                bool install = c.Action == "install";
                paused = true;
                await session.DisconnectAsync();
                try { await ServiceInstall.ChangeAsync(install); }
                finally
                {
                    installed = ServiceInstall.Installed;
                    current = installed && await Task.Run(() => ServiceInstall.Current);
                }
                if (!install)
                {
                    if (WindowsIntegration.LoginEnabled) WindowsIntegration.SetLogin(false);
                    offered = true;
                    return "后台服务已卸载";
                }
                if (!current) throw new InvalidDataException("后台服务尚未就绪，请在设置中重试。");
                if (State.Nodes.Count == 0) { paused = false; return "后台服务已安装"; }
                goto case "connect";
            case "connect":
                paused = false;
                retry = DateTimeOffset.UtcNow.AddSeconds(15);
                await session.ConnectAsync();
                return "TUN 已连接";
            case "disconnect":
                paused = true;
                await session.DisconnectAsync();
                return "TUN 已断开";
            case "login":
                WindowsIntegration.SetLogin(!WindowsIntegration.LoginEnabled);
                return "登录设置已更新";
            case "select":
                await session.SelectAsync(c.Value);
                return "节点已选择";
            case "test":
                await session.TestAsync();
                return $"{session.Delays!.Values.Count(d => d > 0)} / {State.Nodes.Count} 个节点测试通过";
            case "clear":
                journal.Clear();
                return "日志已清空";
            case "linkChoose" or "linkSave" or "linkRemove":
                session.ChangeLinks(Links.Edit(State, c.Action, c.Value, c.Input));
                return "测试链接已保存";
            case "activatePage" or "copyPage" or "renamePage" or "removePage" or "saveRule" or "removeRule":
                var next = RuleEdits.Edit(State, c.Action, c.Page, c.Value, c.Decision);
                var (_, reply) = await session.EditAsync(next);
                if (c.Action is "copyPage" or "renamePage" or "removePage") return "规则页已保存";
                if (c.Page != State.ActivePage) return "规则已保存，启用此方案后生效";
                if (!Online) return "已保存，连接时生效";
                if (c.Action == "activatePage") return RoutingMessage($"已启用「{State.ActivePage}」", reply);
                var target = Profile.Normalize(c.Value, c.Action == "removeRule" ? "proxy" : c.Decision).Value;
                var action = c.Decision == "proxy" ? "代理" : "直连";
                return RoutingMessage(c.Action == "removeRule" ? $"已移除 {target} 的规则" : $"{target} 已设为{action}", reply);
            case "feedAdd" or "feedImport" or "feedRemove" or "feedUpdate" or "updateAll" or "hours":
                return await EditFeedsAsync(c);
            default: throw new InvalidDataException("请选择有效操作。");
        }
    }

    async Task<string> EditFeedsAsync(Command c)
    {
        var feeds = State.Entries.Select(e => e.Feed).ToList();
        HashSet<string> refresh = [];
        int hours = State.Hours;
        switch (c.Action)
        {
            case "feedAdd":
                var add = Feeds.Create(c.Value, c.Input, c.Agent);
                if (feeds.Any(f => f.Url == add.Url)) throw new InvalidDataException("已有相同订阅。");
                feeds.Add(add);
                break;
            case "feedImport":
                using (var picker = new OpenFileDialog
                {
                    Title = "选择 v2rayN 的 guiConfigs 文件夹中的 guiNDB.db",
                    Filter = "v2rayN 数据库 (guiNDB.db)|guiNDB.db|SQLite 数据库 (*.db)|*.db",
                    RestoreDirectory = true
                })
                {
                    if (picker.ShowDialog(this) != DialogResult.OK) return "已取消导入";
                    var imported = Feeds.Import(picker.FileName);
                    foreach (var f in imported)
                    {
                        int existing = feeds.FindIndex(x => x.Url == f.Url);
                        if (existing >= 0) feeds[existing] = f;
                        else feeds.Add(f);
                        refresh.Add(f.Url);
                    }
                }
                break;
            case "hours":
                if (c.Index is not (0 or 1 or 6 or 12 or 24)) throw new InvalidDataException("更新间隔无效。");
                hours = c.Index;
                break;
            case "updateAll": refresh.UnionWith(feeds.Select(f => f.Url)); break;
            default:
                if (c.Index < 0 || c.Index >= feeds.Count || feeds[c.Index].Name != c.Value)
                    throw new InvalidDataException("订阅已发生变化，请重新选择。");
                if (c.Action == "feedRemove") feeds.RemoveAt(c.Index);
                else refresh.Add(feeds[c.Index].Url);
                break;
        }
        await session.SaveFeedsAsync(feeds, refresh, hours, shutdown.Token);
        return c.Action switch
        {
            "hours" => "自动更新设置已保存", "feedRemove" => "订阅已移除",
            _ => $"订阅已更新，共 {State.Nodes.Count} 个节点"
        };
    }
}
