using System.ServiceProcess;

namespace Flow;

internal static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        // The installer and service never create a browser or access the user's library.
        if (args is ["--service", var sid] && !Environment.UserInteractive)
        {
            ServiceBase.Run(new FlowService(sid));
            return 0;
        }
        if (args is ["--install" or "--remove", _])
        {
            try { ServiceInstall.Apply(args[0] == "--install"); return 0; }
            catch { return 1; }
        }
        if (args.Length > 0 && args is not ["--login"]) return 1;
        ApplicationConfiguration.Initialize();
        using var mutex = new Mutex(true, @"Local\cn.astation.mihomo.Flow", out bool created);
        if (!created)
        {
            MessageBox.Show("Flow 正在运行，请从系统托盘打开窗口。", "Flow");
            return 0;
        }
        Library library;
        try
        {
            library = Storage.Load();
            Engine.RemoveStaleRuns(Storage.Root);
        }
        catch
        {
            MessageBox.Show("无法读取本地数据，请检查当前 Windows 账户和数据目录权限。\n" + Storage.Root,
                "Flow", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
        if (File.Exists(Path.Combine(AppContext.BaseDirectory, "WebView2Loader.dll")))
            Microsoft.Web.WebView2.Core.CoreWebView2Environment.SetLoaderDllFolderPath(AppContext.BaseDirectory);
        using var session = new Session(library);
        using var form = new MainForm(session, args is ["--login"]);
        Application.Run(form);
        return 0;
    }
}
