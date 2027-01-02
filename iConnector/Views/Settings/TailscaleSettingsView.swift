import SwiftUI
import SwiftData

struct TailscaleSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \SSHKeyItem.createdAt, order: .reverse) private var keys: [SSHKeyItem]
    @Query private var existingHosts: [ServerHost]

    @Bindable var tsManager: EmbeddedTailscaleManager
    @Bindable var keepAliveManager: BackgroundKeepAliveManager

    @State private var authKeyInput = ""
    @State private var showAuthKeySection = false
    @State private var showLogs = false
    @State private var logsText = ""
    @State private var addedPeerIPs: Set<String> = []
    @State private var pingingPeerIPs: Set<String> = []
    @State private var peerPingResults: [String: TsnetPingResult] = [:]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $tsManager.isEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("启用内置 Tailscale（tsnet）")
                                .font(.headline)
                            Text("不占 iOS 系统 VPN，可与 Shadowrocket 全天同时运行")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    .tint(AppTheme.accentGreen)

                    HStack {
                        Text("状态")
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 8, height: 8)
                            Text(tsManager.shortStatusLabel)
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundStyle(statusColor)
                        }
                    }

                    if let tailnet = tsManager.tailnetName, !tailnet.isEmpty {
                        HStack {
                            Text("Tailnet")
                            Spacer()
                            Text(tailnet)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }

                    if let login = tsManager.loginName, !login.isEmpty {
                        HStack {
                            Text("账号")
                            Spacer()
                            Text(login)
                                .font(.system(size: 13))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }

                    if let err = tsManager.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(AppTheme.accentRed)
                    }
                } header: {
                    Text("独立用户态通道")
                }

                if tsManager.isEnabled && !tsManager.isRunning {
                    Section {
                        if let urlStr = tsManager.authURL, let url = URL(string: urlStr) {
                            Button {
                                openURL(url)
                            } label: {
                                HStack {
                                    Spacer()
                                    Label("打开浏览器授权登录 Tailscale", systemImage: "safari.fill")
                                        .font(.headline)
                                    Spacer()
                                }
                                .padding(.vertical, 6)
                            }
                            .listRowBackground(AppTheme.accentBlue)
                            .foregroundStyle(.white)

                            Button {
                                UIPasteboard.general.string = urlStr
                            } label: {
                                Label("复制登录链接", systemImage: "doc.on.doc")
                                    .font(.subheadline)
                            }
                        } else {
                            Button {
                                tsManager.requestLoginURL()
                            } label: {
                                HStack {
                                    if tsManager.isBusy {
                                        ProgressView().padding(.trailing, 6)
                                    }
                                    Text("获取 Tailscale 授权登录链接")
                                }
                            }
                        }

                        DisclosureGroup("或使用 Tailscale Auth Key 静默登录", isExpanded: $showAuthKeySection) {
                            SecureField("粘贴 tskey-auth-...", text: $authKeyInput)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .font(.system(size: 13, design: .monospaced))

                            Button {
                                let key = authKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !key.isEmpty else { return }
                                authKeyInput = ""
                                tsManager.start(authKey: key)
                            } label: {
                                Label("使用 Auth Key 登录", systemImage: "key.fill")
                                    .foregroundStyle(AppTheme.accentGreen)
                            }
                            .disabled(authKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    } header: {
                        Text("授权登录（仅需一次，状态本地持久化）")
                    } footer: {
                        Text("授权成功后，即使开启 Shadowrocket 也不用再打开官方 Tailscale App。授权完成后切回本页面稍等 2 秒即自动变为已连接。")
                    }
                }

                if tsManager.isRunning && !tsManager.peers.isEmpty {
                    Section {
                        ForEach(tsManager.peers) { peer in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(peer.online ? (peer.isDirectP2P ? AppTheme.accentGreen : AppTheme.accentAmber) : AppTheme.textMuted)
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(peer.hostName)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(AppTheme.textPrimary)
                                            if peer.isDirectP2P {
                                                BadgePill("已打洞直连", icon: "bolt.fill", tint: AppTheme.accentGreen)
                                            } else if peer.isActiveTraffic {
                                                BadgePill(peer.compactTunnelBadge, icon: "arrow.triangle.branch", tint: AppTheme.accentAmber)
                                            }
                                        }
                                        Text("\(peer.ip) · \(peer.os)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(AppTheme.textSecondary)
                                        Text(peer.detailedTunnelText)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(peer.isDirectP2P ? AppTheme.accentGreen : (peer.isActiveTraffic ? AppTheme.accentAmber : AppTheme.textMuted))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if peer.online {
                                        Button {
                                            runPeerPing(peer)
                                        } label: {
                                            if pingingPeerIPs.contains(peer.ip) {
                                                ProgressView()
                                                    .controlSize(.mini)
                                            } else {
                                                Text("打洞测速")
                                                    .font(.caption.bold())
                                                    .foregroundStyle(AppTheme.accentBlue)
                                            }
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(pingingPeerIPs.contains(peer.ip))
                                    }
                                    if alreadyHasHost(ip: peer.ip) || addedPeerIPs.contains(peer.ip) {
                                        Text("已添加")
                                            .font(.caption)
                                            .foregroundStyle(AppTheme.textMuted)
                                    } else if peer.os.lowercased() == "linux" || peer.os.lowercased() == "macos" {
                                        Button("添加") {
                                            quickAddHost(for: peer)
                                        }
                                        .font(.caption.bold())
                                        .foregroundStyle(AppTheme.accentGreen)
                                        .buttonStyle(.borderless)
                                    }
                                }

                                if let pingRes = peerPingResults[peer.ip] {
                                    Text(pingRes.summaryText)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(pingRes.direct ? AppTheme.accentGreen : (pingRes.error == nil ? AppTheme.accentAmber : AppTheme.accentRed))
                                        .padding(.leading, 18)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text("同 Tailnet 设备与打洞状态（\(tsManager.peers.count)）")
                    } footer: {
                        Text("绿色「已打洞直连」表示 P2P UDP 直连已建立；琥珀色「DERP」表示走中继转发。点「打洞测速」可主动触发 DISCO 打洞并查看实时延迟。")
                    }
                }

                Section {
                    Picker("后台静默保活时长", selection: $keepAliveManager.keepAliveOption) {
                        ForEach(BackgroundKeepAliveOption.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }

                    Toggle(isOn: $keepAliveManager.autoRestoreLastSession) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("重开 App 自动恢复上次会话")
                            Text("划掉退出后再次打开时，自动连回上次的服务器")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    .tint(AppTheme.accentGreen)
                } header: {
                    Text("后台保活与无感重连")
                } footer: {
                    Text("切后台时播放零音量静音轨（不会打断音乐或通话）保持 Tailscale 与 SSH 在线，超时后自动停止省电；超过时长断开后，切回前台也会自动静默重连。")
                }

                Section("维护与日志") {
                    Button {
                        tsManager.refreshStatusNow()
                    } label: {
                        Label("刷新连接状态", systemImage: "arrow.clockwise")
                    }

                    Button {
                        showLogs.toggle()
                        if showLogs {
                            Task {
                                logsText = await tsManager.fetchLogs()
                            }
                        }
                    } label: {
                        Label(showLogs ? "隐藏内核日志" : "查看 tsnet 运行日志", systemImage: "doc.plaintext")
                    }

                    if showLogs {
                        ScrollView {
                            Text(logsText.isEmpty ? "暂无日志" : logsText)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(AppTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 200)
                    }

                    if tsManager.isRunning || tsManager.needsLogin {
                        Button(role: .destructive) {
                            tsManager.logoutAndReset()
                        } label: {
                            Label("注销并重置内置节点", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.background)
            .navigationTitle("连接与保活设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(AppTheme.accentGreen)
                }
            }
            .onAppear {
                tsManager.startIfEnabled()
                tsManager.refreshStatusNow()
            }
        }
    }

    private var statusColor: Color {
        if !tsManager.isEnabled { return AppTheme.textMuted }
        if tsManager.isRunning { return AppTheme.accentGreen }
        if tsManager.needsLogin { return AppTheme.accentBlue }
        return AppTheme.accentAmber
    }

    private func runPeerPing(_ peer: TsnetPeer) {
        pingingPeerIPs.insert(peer.ip)
        Task {
            let res = await tsManager.pingPeer(ip: peer.ip)
            peerPingResults[peer.ip] = res
            pingingPeerIPs.remove(peer.ip)
        }
    }

    private func alreadyHasHost(ip: String) -> Bool {
        existingHosts.contains { $0.hostname == ip }
    }

    private func quickAddHost(for peer: TsnetPeer) {
        let host = ServerHost(
            alias: peer.hostName,
            hostname: peer.ip,
            port: 22,
            username: "root",
            authType: .privateKey,
            sshKeyID: keys.first?.id,
            ptyMode: .fixed100x40,
            autoCommand: "tmux attach || tmux new",
            keepAliveInterval: 30
        )
        modelContext.insert(host)
        try? modelContext.save()
        addedPeerIPs.insert(peer.ip)
    }
}
