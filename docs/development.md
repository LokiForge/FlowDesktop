# 构建与验证

[首页](../README.md) · [使用指南](usage.md) · [发布记录](https://github.com/LokiForge/VeyKite/releases)

VeyKite 用同一份 [Slint 界面](../ui/app.slint)和 [Rust 客户端](../src/main.rs)构建两个平台。依赖由 [Cargo.lock](../Cargo.lock) 锁定。使用 Apple 芯片 Mac、Xcode 命令行工具、rustup、Rust 1.95 或更高版本、Python 3.13 和 MinGW-w64。

```sh
brew install mingw-w64 python@3.13
rustup target add aarch64-apple-darwin x86_64-pc-windows-gnu
bash Scripts/build-release.sh
```

可用 PYTHON_BIN 指定带 venv 的 Python 3.11 以上解释器。首次构建从上游下载 Mihomo，验证锁定的 SHA-256。分流规则已随仓库提供。可用 `bash Scripts/fetch-rules.sh` 恢复锁定版本。

| 任务 | 命令 |
| --- | --- |
| 测试共用逻辑与本地内核 | `bash Scripts/fetch-core.sh && cargo test --release --locked` |
| 验证 Mac 服务组件 | `FLOW_BENCH=1 swift test` |
| 构建 Apple Silicon 镜像 | `bash Scripts/package-macos.sh` |
| 交叉编译 Windows x64 压缩包 | `bash Scripts/build-windows.sh` |
| 模拟数据界面预览 | `dist/VeyKite.app/Contents/MacOS/VeyKite --preview .build/preview` |
| 校验打包内核与超时处理 | `dist/VeyKite.app/Contents/MacOS/VeyKite --check-offline` |
| 手动查询公开 Release 元数据 | `dist/VeyKite.app/Contents/MacOS/VeyKite --check-update` |

预览和离线测试使用模拟节点，不启用 TUN。[代理测试](../Scripts/check-proxy.py) 使用真实本机内核和模拟系统设置，覆盖手动关闭和主进程退出时的恢复。测试不包括真实系统代理写入、Windows UAC、真实网络接管、DNS、睡眠恢复和登录项。Windows 程序也支持 `--check-offline`，可以用 PowerShell 的 Start-Process -Wait -PassThru 核对 ExitCode。0 表示通过。

## 代码入口

- [app.rs](../src/app.rs) 和 [model.rs](../src/model.rs) 处理节点、订阅、测速、规则编辑、切换与失败回滚。[agent.rs](../src/agent.rs) 管理日志和配置文件。
- [engine.rs](../src/engine.rs) 用于双端离线内核、系统代理与 Windows TUN。[system.rs](../src/system.rs) 在父进程通信结束时恢复系统设置。平台设置分别由 [SystemProxy.swift](../Sources/Flow/SystemProxy.swift) 和 [proxy.rs](../src/windows/proxy.rs) 管理。[windows.rs](../src/windows.rs) 对接 DPAPI、账户启动项、Windows 提权进程、命名管道和虚拟网卡。
- Mac 使用 [VeyKiteHost](../Sources/Flow/main.swift) 对接旧版数据、登录项、安装和权限。[FlowService](../Sources/FlowService/main.swift) 通过 Unix 套接字处理特权 TUN 操作，保留原有 Swift 内核控制和进程识别。
- [update.rs](../src/update.rs) 按正式版本号与平台附件检查更新。公开 API 受限时使用 GitHub 的最新发布页和附件列表。[updater.rs](../src/updater.rs) 管理定时检查、下载进度和重启时机。[安装器](../src/update/installer.rs) 参考 [CodexPanes 2.4.10](https://github.com/LokiForge/CodexPanes/tree/v2.4.10/src/updates)，适配 VeyKite 的多文件 ZIP、DMG 和代理退出流程。

## 应用名称与图标

[图标脚本](../Scripts/Icon.swift) 绘制彩色风筝图标。修改后运行 `swift Scripts/Icon.swift --export` 更新 Slint 与系统托盘共用的 `ui/kite.png` 和 Windows 的 `Windows/VeyKite.ico`。构建 Mac 版时会生成配套的 ICNS 文件。

为兼容 Flow 1.4.0，保留 Mac 的应用标识、配置文件名、FlowService 服务名，以及 Windows 的账户目录和登录启动注册表项。发布附件和更新检测统一使用 VeyKite。

## 更新验证

打包后，`Scripts/build-release.sh` 会对实际 DMG 和 ZIP 运行安装器测试。Mac 测试在临时目录中挂载和验证应用，模拟安装成功和启动失败后的原子回滚。Windows ZIP 测试检查文件清单、程序架构和版本，在临时目录中演练多文件替换。它不能替代 Windows 实机上的运行文件替换和重启测试。

如需单独检查线上下载和摘要，可运行以下命令。该测试仅下载当前平台的公开安装包，不安装。

```sh
cargo test --release --locked update::installer::tests::published_binary_matches_release_checksum -- --ignored --exact
```

## 发布

同步 Cargo.toml、Cargo.lock、Resources/Info.plist 和 Windows/app.manifest 中的版本。打包过程会检查 DMG 的签名、架构、布局和内容，以及 ZIP 的 PE 架构、动态依赖和规则文件。使用 [Actions 示例](build.yml.example)时，将其放在 .github/workflows/build.yml。工作流仅上传构建产物。

构建脚本在终端输出两个安装包的 SHA-256。为已测试的提交创建形如 v1.5.1 的标签，在 GitHub Release 草稿中只上传 `VeyKite-macOS-arm64.dmg` 和 `VeyKite-Windows-x64.zip`，核对 GitHub 的附件摘要后再发布。不要提交个人数据或真实日志。

固定包名和目录结构是自动更新协议的一部分。调整文件清单时请核对 [Windows ZIP](../src/update/installer/archive.rs) 和 [Mac DMG](../src/update/installer/package.rs) 的允许列表，并确保旧版仍能验证并启动新包。
