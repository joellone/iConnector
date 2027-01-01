# iConnector

一款面向 iOS 的原生 SSH 客户端（Swift + SwiftUI），参考 Termius 深色极客风格，专为 **Tailscale + Shadowrocket 共存**、**`tmux` + AI Agent（如 Antigravity）移动交互** 场景定制。

## 核心特性

- **内置 Tailscale 用户态网络栈（`tsnet`）**：在 App 进程内运行独立的 Tailscale 节点（不占用 iOS 系统 VPN 槽位），可与 **Shadowrocket** 等代理工具全天同时开启，无需服务器暴露公网 22 端口。
- **共享 Tailscale 内置浏览器**：通过 `tsnet` 本地智能分流 SOCKS5 代理 + `WKWebsiteDataStore.proxyConfigurations`，在开着 Shadowrocket 时也能直接访问 Tailnet 内网 Web 服务（HTTP / HTTPS / WebSocket / 自签名证书），支持书签、Tailnet 服务器端口快捷打开，以及点击终端链接（含 `localhost` 自动映射）直接跳转。
- **后台静默保活 & 无感自动重连**：支持可配置时长的静音后台保活（不打断音乐与通话）、切回前台自动探活、静默无缝重连、重连期间消息排队，以及重开 App 自动恢复上次会话。
- **防刷屏固定 PTY 分辨率**：支持锁定固定终端尺寸（如 `100×40` / `80×40` / `120×45`），弹出键盘、切换界面或断线重连均不发送 `SIGWINCH`，避免 TUI Agent 反复重绘历史输出，支持双指缩放与屏宽自适应。
- **Agent 友好双模式输入**：底部提供原生 iOS 多行中文/语音输入栏（支持 Bracketed Paste 一次发送），配合高频控制键（`ESC`、`Ctrl+C`、`Tab`、`⇧Tab`、方向键、`⌫`、`tmux` 快捷菜单），可一键切换“直连终端键盘”。
- **双指 `tmux` 翻页手势**：双指平行上下滑动即可平滑翻页（自动兼容 `mouse on` 与默认 `Ctrl+B [` copy-mode），与双指缩放零冲突。
- **后台多会话常驻**：点左上角 `⌄` 最小化返回主机列表时持续保持 SSH 连接与终端内容，随时一键瞬回。
- **Ed25519 / RSA 私钥与 SSH Config 导入**：支持本地生成 Ed25519 密钥对、导入 OpenSSH 私钥（加密存于系统 Keychain）及粘贴 `~/.ssh/config` 批量导入主机。

## 技术栈

- **UI / 存储**：SwiftUI、SwiftData、Keychain
- **SSH 协议栈**：[Citadel](https://github.com/orlandos-nl/Citadel) + `NIOTransportServices`（Apple `Network.framework`）
- **终端仿真**：[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
- **内置 Tailscale**：[tailscale.com/tsnet](https://pkg.go.dev/tailscale.com/tsnet) 编译为 iOS `arm64` `XCFramework`（源码位于 `TsnetBridge/`）

## 本地构建步骤

### 1. 构建内置 Tailscale XCFramework

需要安装 Go（`brew install go`）和 Xcode：

```bash
chmod +x TsnetBridge/build_xcframework.sh
./TsnetBridge/build_xcframework.sh
```

脚本会在 `Frameworks/TsnetBridge.xcframework` 生成 iOS `arm64` 静态库。

### 2. 打开 Xcode 编译装机

1. 打开 `iConnector.xcodeproj`（首次解析 `SwiftTerm` 时允许信任 `SwiftTermBuildInfoPlugin`）。
2. 在 Target `iConnector` → **Signing & Capabilities** 中选择你的 Apple Developer / Personal Team，并修改为唯一的 Bundle Identifier。
3. 连接已开启「开发者模式」的 iPhone，点击 **Run** 安装即可。
