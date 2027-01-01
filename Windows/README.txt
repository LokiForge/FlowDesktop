Flow for Windows · 1.3.1 预览版 1
Windows 10 / 11 x64    |    Mihomo v1.19.35

启动和升级

1. 在旧版托盘菜单中选择「退出 Flow」。将新压缩包完整解压到本地文件夹。
   保留 WebView2Loader.dll 和 core 文件夹，用普通 Windows 账户打开 Flow.exe。
   旧 Windows 预览版同一账户下的订阅、节点、规则和测试链接将继续使用。
   如果显示「TUN 待更新」，点击该状态，按提示授权更新后台服务。
2. 若界面提示缺少运行时，请按微软指引安装 Microsoft Edge WebView2 Evergreen。
   https://developer.microsoft.com/microsoft-edge/webview2/
   .NET 已随包提供。界面文件嵌在程序内，使用本地数据。
3. 在「订阅」页添加可信的 HTTPS 订阅，或从 v2rayN 的 guiConfigs 中选择 guiNDB.db。
   默认每 12 小时更新，支持手动更新和移除。订阅更新失败会保留原数据。
4. 首次有节点时可选择安装 TUN 服务。授权前请先清除原客户端设置的系统代理，
   并断开其他 TUN 或 VPN。暂不安装也能查看节点、编辑规则和测试延迟。
5. 管理员确认后，FlowTun 服务将在系统启动时运行，只接受安装账户的本机请求。
   服务程序和内核放在 %ProgramFiles%\cn.astation.FlowTun。打开 Flow 时自动连接。
   连接中断会重试，手动断开后本次不再重试。隧道停止时系统可能直连。
   Flow 只使用 TUN，不更改系统代理。

窗口和托盘

「节点」单击切换节点，支持搜索、按延迟排序和实时上下行速率。
点击左上方的 TUN 状态可连接或断开。点测速地址进入「测试链接」管理多个公开网址。
只有点击「测试延迟」时才请求测速地址。请勿将密钥放在测试网址中。
「规则」选择方案后点「启用」。全局和直连可复制后编辑。
连接期间，点击箭头可在代理和直连之间切换。启用页的修改立即应用，其他页只保存。
Flow 确认内核已加载新规则后，会关闭需要更换出口的旧连接。应用重连后使用新规则。
更具体的域名或网段规则优先。删除例外或切回「绕过大陆」时，部分连接需要重新匹配。
状态栏会显示关闭的连接数量或提示。若浏览器未自动重连，可刷新页面。日志保留历史记录。
后台服务直接读取 %ProgramFiles%\cn.astation.FlowTun\core\rules 中的四个规则文件。
加载「绕过大陆」时会核对四份规则集的条目数。加载失败时保留或恢复原方案。
如果原方案也无法恢复，内核会停止并报告错误，请检查安装文件并重新连接。
「日志」可筛选 info 或 error，搜索进程、PID、目标和规则，复制域名或 IP，清空全部记录。
每秒采样可能遗漏短连接。仅能可靠匹配的部分 IPv4 TCP 连接有 PID。
关闭窗口会收起到系统托盘，双击图标重新打开，右键可更新订阅或退出。
右上角齿轮可设置登录启动，默认关闭。移动解压目录后需重新开启。

数据和卸载

本地数据位于 %LOCALAPPDATA%\cn.astation.mihomo\Flow。
library.dat 使用当前 Windows 账户的数据保护功能保存订阅和设置。
运行中会生成含明文节点的临时文件，正常结束时清理。
Agent 子目录中的 info.jsonl、error.jsonl、direct-failures.jsonl 每种保留最近 500 条。
nodes.json 为节点清单，status.json 为连接状态和配置校验结果。
仅编辑 config.json，可设置 selectedNode、activePage 和 pages。保留三个内置方案。
自定义规则格式为 {"value":"example.org","decision":"proxy"}，直连填 direct。
无效文件会保留供修正，原配置继续使用。配置校验信息见 status.json 的 appliedSHA256 和 error。
日志和配置含访问目标及节点名称，分享前请检查隐私。

卸载前请在齿轮菜单选择「卸载 TUN 服务」，再退出 Flow 并删除解压文件夹。
如需同时清除个人数据，另行删除上述 Flow 数据目录。

此预览版未签名。Windows 实机上的服务安装、TUN、DNS、登录启动与托盘仍待验证。
内核许可见 core\Mihomo-LICENSE，规则来源与许可见 core\rules\NOTICE.txt 和 LICENSE。
对应内核源码 https://github.com/MetaCubeX/mihomo/tree/v1.19.35
其他组件许可见 licenses 文件夹。
