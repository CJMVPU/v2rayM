# v2rayM

v2rayM 是基于 [v2rayN](https://github.com/2dust/v2rayN) 的原生 macOS 代理客户端，支持 macOS 15 及以上版本。当前版本为 **0.9.8**，内置 **Xray 26.11.9（Darwin 修复版 M3）**。

## 开始使用

1. 打开安装镜像，将 v2rayM 拖入「应用程序」。更新已有安装时，先退出旧版。
2. 点击主页的节点名称进入节点页，导入节点并设为当前节点。支持 SIP008 Shadowsocks JSON 和 WireGuard 配置，每个 WireGuard Peer 会生成一个节点。
3. 从标题栏或菜单栏开启「系统代理」或「TUN」。两种模式互斥，关闭当前开关即可停止代理。首次使用 TUN 时，先关闭其他 VPN/TUN，再到设置中注册后台服务并按 macOS 提示授权。

| 在主页点击 | 可以做什么 |
| --- | --- |
| 中央圆盘 | 打开设置，调整代理参数、路由和 DNS，管理 TUN 助手，更新 GeoIP/GeoSite 分流数据 |
| 城市与节点名称 | 管理节点、导入配置和测试延迟 |
| 近期连接卡片 | 查看日志。滚到末尾时跟随新记录，阅读历史时保持当前位置 |

在子页面概览点击标题栏签名或按 Esc 返回主页。关闭窗口后，代理继续在菜单栏运行。应用使用独立数据目录 `~/Library/Application Support/v2rayM/`。日志跨模式切换保留，最多 10,000 条，另有字符总量限制；开启内核文件日志后可在该目录的 `guiLogs/` 查看。

## 运行方式

SwiftUI 与 AppKit 管理窗口、输入和文本，RealityKit 绘制界面。Swift 读取 SQLite 节点库并生成配置，普通代理与 TUN 的流量都由主进程内的 Xray 动态库转发。TUN 另由按需启动的签名助手创建系统隧道、管理路由和 DNS。Xray 随 App 升级，分流数据可以单独更新。[运行架构](docs/macos-architecture.md) · [TUN 助手](docs/macos-tun-helper.md)

## XHTTP 连接与唤醒

内嵌 Xray 对未设置 XMUX 或全部为零的 XHTTP 节点，按需建立最多 6 个复用客户端。各客户端随机选择 300～600 个 HTTP 请求和 600～1200 秒的上限，先到的条件生效。到期后新请求改用其他客户端，原有流可继续传输。自定义的非零 XMUX 参数按原配置生效。

已复用的 HTTP/2 流等待响应头超过 3 秒时，新请求优先使用其他健康客户端。等到 10 秒仍未获得响应头会取消该次等待并淘汰异常客户端。正常返回响应头的下载不受这个时间限制。唤醒后，如果物理路径和 TUN 会话仍有效，普通 XHTTP 节点优先更新 HTTP/2 与 DoH 连接池。切网、助手失联等情况仍使用原有恢复流程。

平时只汇总实际流量的成功、失败与耗时。普通 XHTTP 节点在唤醒或集中失败时可通过代理向设置中的 HTTPS 延迟测试地址发送 HEAD 请求，不跟随重定向。连续失败会分开更新连接池。只有代理传输持续失败、局部更新无效且至少两次探测失败时，才申请整体恢复，两次此类申请至少间隔 10 分钟。整体恢复会中断活动连接。可在日志中查找「网络唤醒」「代理 HTTPS 检查」「已更新 XHTTP」「已更新 DoH」。

## 构建与验证

[构建与打包指南](docs/build-and-test.md)包含从干净检出生成签名 App 和 DMG 的命令、原生测试和隔离回环入口。开发签名包用于本机验证，公开分发还需 Developer ID 签名、公证与干净机器验收。

维护者可从[文档目录](docs/README.md)查找模块职责、上游同步政策及历次审查记录。项目保留上游 Git 历史和 [GPL-3.0 许可证](LICENSE)。随包字体采用 [SIL Open Font License](macos/Native/Sources/V2rayM/Resources/Fonts/OFL.txt)，离线定位数据保留 [DB-IP 归属](macos/Native/Sources/V2rayM/Resources/Globe/ATTRIBUTION.txt)。
