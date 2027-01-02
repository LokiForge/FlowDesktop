VeyKite 1.4.1 · Windows 10 / 11 x64
https://github.com/LokiForge/VeyKite

1. 从 Flow 迁移时，先关闭旧版登录启动。如使用 1.3.1，请在齿轮菜单卸载已安装的 FlowTun 服务。
   从托盘退出旧版。
   新版不使用该服务。把 ZIP 完整解压到新文件夹，保留 core 目录。
   直接运行 VeyKite.exe，无需 .NET、WebView2 或额外的命令行工具。
2. 「订阅」添加 HTTPS 链接，点「更新」，或在「节点」直接粘贴单个节点分享链接。
   默认手动更新。「测试链接」管理测速地址。「测试延迟」可以在未连接时使用。
   全部超时表示本轮没有成功的测速结果，可换一个测试地址再试。
3. 关闭其他 TUN、VPN 和系统代理。在「节点」点「连接」并按 Windows 提示授权。
   主窗口以普通用户身份运行。只有连接时需要临时提升权限，断开或退出会结束辅助进程。
   关闭窗口会收起到托盘。隧道停止时系统可能直连。
4. 「规则」中切换方案并点「启用」。全局和直连可复制为可编辑的方案。
   「设置」可开启登录启动、检查更新。找到新版本后打开发布页，退出旧版再解压新版。
5. 旧版数据保留。当前账户的数据位于 %LOCALAPPDATA%\cn.astation.mihomo\Flow，
   library-v2.dat 使用 Windows 数据保护 API。Agent 目录包含访问记录和节点名，请勿公开。
   卸载前请关闭登录启动，退出 VeyKite，删除解压目录。个人数据请按需另行删除。

本版本未签名，Windows 服务迁移、UAC 和实际 TUN 接管仍待实机验收。
Mihomo v1.19.35 及规则数据的来源与许可见 core 下的 NOTICE.txt 和 rules 目录。
Made with Slint · https://slint.dev
