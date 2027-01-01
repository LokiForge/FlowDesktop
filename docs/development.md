# 构建和测试

[首页](../README.md) · [使用指南](usage.md) · [发布记录](https://github.com/LokiForge/FlowDesktop/releases)

## macOS 14 及以上 · Apple 芯片

在项目根目录使用 Xcode 命令行工具运行以下命令。

```sh
bash Scripts/package-macos.sh
swift test
```

输出为 `dist/Flow-macOS-arm64.dmg`、同名 SHA-256 校验文件和 `dist/Flow.app`，使用本机临时签名，未进行开发者签名或公证。首次构建从官方 GitHub 下载内核，按锁定的 SHA-256 验证。规则已随仓库提供，可用 `bash Scripts/fetch-rules.sh` 恢复锁定版本。

如需在开发机替换已安装的 Flow，构建和测试通过后可运行 `bash Scripts/install.sh`。脚本将发布包复制到「应用程序」，验证签名和应用标识，再原子替换 `/Applications/Flow.app`。脚本不会退出正在运行的进程。重新打开应用后使用新版本。

测试使用模拟订阅和不启用 TUN 的临时内核。TUN 配置只用 `mihomo -t` 校验。实际 TUN 接管、DNS、系统睡眠恢复、登录自启及卸载需在允许变更网络时另行验收。

退出 Flow 后可运行 `swift run FlowImport --reload` 从本地缓存重新生成节点列表。`--import-v2rayn` 仅保存订阅，随后请在应用内手动刷新。`--check` 会对当前节点执行联网测试。这些命令均不会开启 TUN。

## Windows x64

在 Mac 上安装 .NET 10 SDK、Python 3 和 Chrome 后可运行以下命令。构建使用锁定的 Windows 内核和仓库内的规则，输出 ZIP 和 SHA-256 校验文件。测试使用同版本的本机内核和模拟数据，不开启 TUN。

```sh
bash Scripts/build-windows.sh
bash Scripts/fetch-core.sh
dotnet run --project Windows/Tests -- .vendor/mihomo Resources/rules
# 使用 Chrome 的临时配置和模拟数据检查内嵌界面
python3 Windows/Tests/preview.py
```

在 Windows 上运行同一组离线测试时，先在 Git Bash 中执行 `bash Scripts/fetch-core-windows.sh`，再运行 `dotnet run --project Windows/Tests -- .vendor/windows-amd64/mihomo.exe Resources/rules`。

## 发布

两个客户端共用发布标签。更新 [Info.plist](../Resources/Info.plist) 的应用版本和构建号，同步 [Flow.csproj](../Windows/Flow.csproj)、[app.manifest](../Windows/app.manifest) 和 [Windows 说明](../Windows/README.txt) 的版本。Windows 仍处于预览期，版本带有 `-preview.N`。

在 Apple 芯片 Mac 上安装上述工具后，运行 `bash Scripts/build-release.sh`，依次测试和构建两个客户端。确认 DMG 挂载检查和 ZIP 文件检查通过。在 `dist` 下运行以下命令。

```sh
shasum -a 256 -c Flow-macOS-arm64.dmg.sha256
shasum -a 256 -c Flow-Windows-x64.zip.sha256
```

为该提交创建形如 `v1.3.1` 的标签，在 GitHub Release 草稿中上传 DMG、ZIP 和两个校验文件。核对摘要后再发布为最新版。首页的下载入口依赖固定文件名。只提交源码和模拟数据预览，勿提交安装包、用户配置或真实日志。

如需启用 GitHub Actions，可将[工作流示例](build.yml.example)保存为 `.github/workflows/build.yml`。它会在推送 main、拉取请求或手动触发时运行上述脚本，把两个包分别上传至 Artifacts。正式发布仍需创建 Release。
