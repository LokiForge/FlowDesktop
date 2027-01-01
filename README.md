# Flow

[Mac 下载](https://github.com/LokiForge/FlowDesktop/releases/latest/download/Flow-macOS-arm64.dmg)　·　[Windows 下载](https://github.com/LokiForge/FlowDesktop/releases/latest/download/Flow-Windows-x64.zip)　·　[使用指南](docs/usage.md)　·　[从源码构建](docs/development.md)　·　[版本记录](https://github.com/LokiForge/FlowDesktop/releases)

Flow 是一款基于 [Mihomo](https://github.com/MetaCubeX/mihomo) 的 macOS 菜单栏和 Windows 托盘客户端。可以切换节点、测试延迟，按域名或 IP 设置直连和代理规则，并在本机查看连接记录。Flow 只使用 TUN，不修改系统代理。

![Windows 预览版的节点页，使用模拟数据展示节点选择、速率和延迟](docs/images/nodes.png)

## 安装

| 平台 | 下载与启动 |
| --- | --- |
| macOS 14 及以上，Apple 芯片 | 打开 [DMG](https://github.com/LokiForge/FlowDesktop/releases/latest/download/Flow-macOS-arm64.dmg)，将 Flow 拖入「应用程序」。使用临时签名，未经 Apple 公证。 |
| Windows 10 / 11 x64 预览版 | 完整解压 [ZIP](https://github.com/LokiForge/FlowDesktop/releases/latest/download/Flow-Windows-x64.zip)，用普通账户运行 `Flow.exe`。已包含 .NET，需要 [WebView2](https://developer.microsoft.com/microsoft-edge/webview2/)。程序未签名。 |

更新前请先在菜单栏或托盘退出旧版。[发布页](https://github.com/LokiForge/FlowDesktop/releases/latest) 提供两份安装包的 SHA-256 校验文件。Windows 的服务安装、TUN 接管和 DNS 仍待实机验证。

## 首次连接

1. 在「订阅」添加自己的 HTTPS 订阅或从 v2rayN 导入。Mac 需点击「刷新」获取节点，也可以在「节点」页粘贴单条分享链接。Windows 添加订阅时会立即获取节点。
2. 关闭其他 VPN 或 TUN，清除旧客户端的系统代理。按提示授权安装后台服务，再选择节点。
3. 在「规则」中启用「绕过大陆」「全局」或「直连」。要为特定网站设置例外，参见[分流指南](docs/usage.md#分流)。

隧道停止时，系统可能直接联网。反馈问题时，请隐去订阅链接、节点凭据和访问记录。

## 内核与规则

安装包内含未经修改的 [Mihomo v1.19.35](https://github.com/MetaCubeX/mihomo/tree/v1.19.35) 和 [meta-rules-dat 规则](Resources/rules/NOTICE.txt)。两者分别遵循[内核许可](Resources/Mihomo-LICENSE)和[规则许可](Resources/rules/LICENSE)。
