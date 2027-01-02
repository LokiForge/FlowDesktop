# VeyKite

[Mac 下载](https://github.com/LokiForge/VeyKite/releases/latest/download/VeyKite-macOS-arm64.dmg)　·　[Windows 下载](https://github.com/LokiForge/VeyKite/releases/latest/download/VeyKite-Windows-x64.zip)　·　[使用指南](docs/usage.md)　·　[从源码构建](docs/development.md)　·　[版本记录](https://github.com/LokiForge/VeyKite/releases)

VeyKite 是基于 [Mihomo](https://github.com/MetaCubeX/mihomo) 的菜单栏与托盘客户端。macOS 和 Windows 共用 Rust 应用逻辑和 Slint 界面，可以管理订阅、粘贴单个节点、测试延迟、按域名或 IP 分流。请自备订阅或节点。节点页和托盘菜单都可以在「系统代理」「TUN」「关闭」之间切换。两个平台统一采用紧凑的深色界面。

![VeyKite 节点页，模拟数据展示节点选择、速率和延迟](docs/images/nodes.png)

## 下载与更新

| 平台 | 安装 |
| --- | --- |
| macOS 14 及以上，Apple 芯片 | 打开 [DMG](https://github.com/LokiForge/VeyKite/releases/latest/download/VeyKite-macOS-arm64.dmg)，将 VeyKite 拖入「应用程序」。使用临时签名，未经 Apple 公证。 |
| Windows 10 / 11 x64 预览版 | 完整解压 [ZIP](https://github.com/LokiForge/VeyKite/releases/latest/download/VeyKite-Windows-x64.zip)，以普通用户身份运行 `VeyKite.exe`。保留 `core` 目录。无需 .NET 和 WebView2。未签名，系统代理、UAC 和 TUN 仍待 Windows 实机验证。 |

**从 Flow 升级**　这次更名请手动下载新版。若开启了登录启动，请先关闭。退出 Flow 后再安装 VeyKite。新版沿用同一账户下的配置和节点。详见[迁移说明](docs/usage.md#安装和升级)。

**从 Windows 版 Flow 1.3.1 升级**　如已安装 FlowTun，请先通过旧版齿轮菜单卸载该服务，再从托盘退出并将新版解压到新目录。新版在开启 TUN 时单独请求授权，断开后结束辅助进程。

**从 1.5.1 起支持应用内更新。** 窗口打开后会自动检查正式版。设置齿轮出现蓝点时，点击齿轮 →「更新并重启」，应用会下载对应平台的安装包、验证并原地更新。安装时网络连接会短暂中断。详见[更新与恢复](docs/usage.md#应用内更新)。

1.4.1 和 1.5.0 只有「查看发布页」，请从上方链接手动安装一次。Windows 请完整解压到可写目录，Mac 请先把应用拖出 DMG。

![设置中的检查更新入口](docs/images/settings.png)

## 首次连接

1. 在「订阅」中保存自己的 HTTPS 链接，再点「更新」。也可以在「节点」中粘贴单条分享链接。
2. 在「节点」点「测试延迟」。全部超时时，可先更换「测试链接」再试。测速无需连接 TUN。
3. 退出其他代理或 VPN。在「节点」选择「系统代理」或「TUN」。要停止接管，选择「关闭」。
4. 在「规则」中启用「绕过大陆」「全局」或「直连」。要为特定网站设置例外，请参见[分流指南](docs/usage.md#分流)。

### 选择连接方式

| 方式 | 适用场景 |
| --- | --- |
| 系统代理 | 浏览器等遵循系统代理的应用。使用本机 HTTP 代理，不启用 TUN。macOS 可能要求授权修改网络设置。 |
| TUN | 需要通过虚拟网卡接管流量时使用，按系统提示授权。 |
| 关闭 | 停止接管并恢复 VeyKite 代管的代理设置，仍可管理订阅、编辑规则和测速。 |

首次使用或从旧版升级后默认关闭。[使用指南](docs/usage.md#连接方式)说明了切换、退出和重启时的行为。

断开时系统可能直接联网。反馈问题时，请隐去订阅链接、节点凭据和访问记录。

## 内核与规则

安装包内含未经修改的 [Mihomo v1.19.35](https://github.com/MetaCubeX/mihomo/tree/v1.19.35) 和 [meta-rules-dat 规则](Resources/rules/NOTICE.txt)。两者分别遵循[内核许可](Resources/Mihomo-LICENSE)和[规则许可](Resources/rules/LICENSE)。

[![Made with Slint](https://raw.githubusercontent.com/slint-ui/slint/master/logo/MadeWithSlint-logo-whitebg.png)](https://slint.dev)
