import SwiftUI
import SwiftData

struct HostListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(SessionStore.self) private var sessionStore
    @Query(sort: [SortDescriptor(\ServerHost.lastConnectedAt, order: .reverse), SortDescriptor(\ServerHost.createdAt, order: .reverse)])
    private var hosts: [ServerHost]
    @Query(sort: \SSHKeyItem.createdAt, order: .reverse)
    private var keys: [SSHKeyItem]

    @State private var searchText = ""
    @State private var presentedSession: TerminalSessionRecord?
    @State private var editingHost: ServerHost?
    @State private var showingNewHost = false
    @State private var showingImportConfig = false
    @State private var showingKeyManager = false
    @State private var showingTailscaleSettings = false
    @State private var copiedPrimaryKey = false
    @State private var hasAttemptedAutoRestore = false
    @State private var tsManager = EmbeddedTailscaleManager.shared
    @State private var keepAliveManager = BackgroundKeepAliveManager.shared

    private var filteredHosts: [ServerHost] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return hosts }
        return hosts.filter {
            $0.alias.localizedCaseInsensitiveContains(query) ||
            $0.hostname.localizedCaseInsensitiveContains(query) ||
            $0.username.localizedCaseInsensitiveContains(query) ||
            $0.notes.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.background.ignoresSafeArea()

                if hosts.isEmpty {
                    emptyStateView
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            quickSummaryHeader

                            if !sessionStore.sessions.isEmpty {
                                activeSessionsStrip
                            }

                            ForEach(filteredHosts) { host in
                                let existingSession = sessionStore.session(for: host.id)
                                HostCardRow(
                                    host: host,
                                    keyName: keyName(for: host),
                                    activeState: existingSession?.manager.state,
                                    tsPeer: tsManager.isEnabled ? tsManager.peer(matchingHost: host.hostname) : nil
                                )
                                .onTapGesture {
                                    connect(to: host)
                                }
                                .contextMenu {
                                    Button {
                                        connect(to: host)
                                    } label: {
                                        Label(existingSession == nil ? "连接" : "恢复会话", systemImage: "terminal")
                                    }
                                    if existingSession != nil {
                                        Button(role: .destructive) {
                                            sessionStore.closeSession(hostID: host.id)
                                        } label: {
                                            Label("断开并关闭会话", systemImage: "xmark.circle")
                                        }
                                    }
                                    Button {
                                        editingHost = host
                                    } label: {
                                        Label("编辑主机", systemImage: "pencil")
                                    }
                                    Button {
                                        UIPasteboard.general.string = host.connectionSubtitle
                                    } label: {
                                        Label("复制连接地址", systemImage: "doc.on.doc")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        deleteHost(host)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 32)
                    }
                }
            }
            .navigationTitle("Hosts")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText, prompt: "搜索主机别名、Tailscale IP 或用户")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingKeyManager = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text("私钥 (\(keys.count))")
                                .font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(AppTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AppTheme.surfaceElevated, in: Capsule())
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showingNewHost = true
                        } label: {
                            Label("新增主机", systemImage: "plus.rectangle.on.rectangle")
                        }
                        Button {
                            showingImportConfig = true
                        } label: {
                            Label("从 ~/.ssh/config 批量导入", systemImage: "doc.text.magnifyingglass")
                        }
                        Divider()
                        Button {
                            showingKeyManager = true
                        } label: {
                            Label("管理 SSH 私钥", systemImage: "key")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(AppTheme.accentGreen)
                    }
                }
            }
            .sheet(isPresented: $showingNewHost) {
                HostEditorView(host: nil)
            }
            .sheet(item: $editingHost) { host in
                HostEditorView(host: host)
            }
            .sheet(isPresented: $showingImportConfig) {
                SSHConfigImportView()
            }
            .sheet(isPresented: $showingKeyManager) {
                KeyManagerView()
            }
            .sheet(isPresented: $showingTailscaleSettings) {
                TailscaleSettingsView(tsManager: tsManager, keepAliveManager: keepAliveManager)
            }
            .onAppear {
                tsManager.startIfEnabled()
                restoreLastSessionIfEnabled()
            }
            .fullScreenCover(item: $presentedSession) { record in
                TerminalSessionView(
                    record: record,
                    host: hosts.first(where: { $0.id == record.hostID })
                )
            }
        }
    }

    private var activeSessionsStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("后台保持中的会话（点击直接恢复）")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AppTheme.textSecondary)
                .padding(.horizontal, 2)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(sessionStore.sessions) { record in
                        HStack(spacing: 8) {
                            Button {
                                presentedSession = record
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(dotColor(for: record.manager.state))
                                        .frame(width: 8, height: 8)
                                    Text(record.alias)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(AppTheme.textPrimary)
                                    Text("恢复")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(AppTheme.accentGreen)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                sessionStore.closeSession(hostID: record.hostID)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(AppTheme.textSecondary)
                                    .frame(width: 20, height: 20)
                                    .background(AppTheme.background.opacity(0.6), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 8)
                        .padding(.vertical, 8)
                        .background(AppTheme.surfaceElevated, in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(AppTheme.accentGreen.opacity(0.35), lineWidth: 1)
                        )
                    }
                }
            }
        }
    }

    private func dotColor(for state: SSHConnectionState) -> Color {
        switch state {
        case .connected: return AppTheme.accentGreen
        case .connecting: return AppTheme.accentAmber
        case .failed: return AppTheme.accentRed
        case .idle, .disconnected: return AppTheme.textMuted
        }
    }

    private var quickSummaryHeader: some View {
        HStack(spacing: 10) {
            Button {
                showingTailscaleSettings = true
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(tsStatusDotColor)
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("内置 Tailscale · 保活 \(keepAliveManager.keepAliveOption.shortLabel)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Text(tsManager.shortStatusLabel)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(tsStatusDotColor)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            if tsManager.isEnabled && tsManager.needsLogin {
                Button {
                    showingTailscaleSettings = true
                } label: {
                    Text("去登录")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(AppTheme.accentBlue, in: Capsule())
                }
                .buttonStyle(.plain)
            } else if let primaryKey = keys.first, !primaryKey.publicKeyOpenSSH.isEmpty {
                Button {
                    UIPasteboard.general.string = primaryKey.publicKeyOpenSSH
                    copiedPrimaryKey = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedPrimaryKey = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedPrimaryKey ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(copiedPrimaryKey ? "已复制公钥" : "复制公钥")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(copiedPrimaryKey ? AppTheme.accentGreen : AppTheme.accentBlue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background((copiedPrimaryKey ? AppTheme.accentGreen : AppTheme.accentBlue).opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(tsManager.needsLogin ? AppTheme.accentBlue.opacity(0.6) : AppTheme.border, lineWidth: 1)
        )
    }

    private var tsStatusDotColor: Color {
        if !tsManager.isEnabled { return AppTheme.textMuted }
        if tsManager.isRunning { return AppTheme.accentGreen }
        if tsManager.needsLogin { return AppTheme.accentBlue }
        return AppTheme.accentAmber
    }

    private var emptyStateView: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(AppTheme.accentGreen.opacity(0.14))
                    .frame(width: 78, height: 78)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(AppTheme.accentGreen)
            }

            VStack(spacing: 8) {
                Text("欢迎使用 iConnector")
                    .font(.title2.bold())
                    .foregroundStyle(AppTheme.textPrimary)
                Text("专为 Tailscale + tmux + Antigravity 打造的移动端 SSH 客户端。\n先导入你的 Ed25519 私钥，再添加或批量导入主机。")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            VStack(spacing: 12) {
                Button {
                    showingKeyManager = true
                } label: {
                    Label("1. 导入或生成 SSH 私钥", systemImage: "key.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(AppTheme.textPrimary)
                }

                Button {
                    showingNewHost = true
                } label: {
                    Label("2. 添加第一台服务器", systemImage: "plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(AppTheme.accentGreen, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(Color.black)
                }

                Button {
                    showingImportConfig = true
                } label: {
                    Label("粘贴 ~/.ssh/config 批量导入", systemImage: "doc.on.clipboard")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.accentBlue)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 32)
        }
    }

    private func keyName(for host: ServerHost) -> String? {
        guard let keyID = host.sshKeyID else { return nil }
        return keys.first(where: { $0.id == keyID })?.name
    }

    private func restoreLastSessionIfEnabled() {
        guard !hasAttemptedAutoRestore else { return }
        hasAttemptedAutoRestore = true
        guard keepAliveManager.autoRestoreLastSession,
              presentedSession == nil,
              let lastID = keepAliveManager.loadLastActiveHostID(),
              let targetHost = hosts.first(where: { $0.id == lastID }) else {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if presentedSession == nil {
                connect(to: targetHost)
            }
        }
    }

    private func connect(to host: ServerHost) {
        host.lastConnectedAt = Date()
        try? modelContext.save()
        let record = sessionStore.openOrReuseSession(for: host)
        presentedSession = record
    }

    private func deleteHost(_ host: ServerHost) {
        sessionStore.closeSession(hostID: host.id)
        KeychainService.shared.deleteHostPassword(hostID: host.id)
        modelContext.delete(host)
        try? modelContext.save()
    }
}

private struct HostCardRow: View {
    let host: ServerHost
    let keyName: String?
    let activeState: SSHConnectionState?
    let tsPeer: TsnetPeer?

    var body: some View {
        HStack(spacing: 14) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    (host.isTailscaleAddress ? AppTheme.accentBlue : AppTheme.accentGreen).opacity(0.28),
                                    AppTheme.surfaceElevated
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 46, height: 46)
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(host.isTailscaleAddress ? AppTheme.accentBlue : AppTheme.accentGreen)
                }

                if let activeState {
                    Circle()
                        .fill(activeState.isConnected ? AppTheme.accentGreen : AppTheme.accentAmber)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(AppTheme.surface, lineWidth: 2))
                        .offset(x: 3, y: -3)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(host.alias)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    if let activeState {
                        BadgePill(
                            activeState.isConnected ? "运行中" : "已打开",
                            icon: "bolt.horizontal.fill",
                            tint: activeState.isConnected ? AppTheme.accentGreen : AppTheme.accentAmber
                        )
                    } else if host.isTailscaleAddress {
                        BadgePill("Tailscale", tint: AppTheme.accentBlue)
                    }
                    if let tsPeer, (tsPeer.isDirectP2P || activeState != nil || tsPeer.isActiveTraffic) {
                        BadgePill(
                            tsPeer.compactTunnelBadge,
                            icon: tsPeer.isDirectP2P ? "bolt.fill" : "arrow.triangle.branch",
                            tint: tsPeer.isDirectP2P ? AppTheme.accentGreen : AppTheme.accentAmber
                        )
                    }
                }

                Text(host.connectionSubtitle)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    BadgePill(
                        host.resolutionBadgeText,
                        icon: host.ptyMode.isLocked ? "lock.fill" : "arrow.up.left.and.arrow.down.right",
                        tint: host.ptyMode.isLocked ? AppTheme.accentGreen : AppTheme.accentAmber
                    )
                    if let keyName {
                        BadgePill(keyName, icon: "key.fill", tint: AppTheme.textSecondary)
                    }
                    if !host.autoCommand.trimmingCharacters(in: .whitespaces).isEmpty {
                        BadgePill("auto-cmd", icon: "bolt.fill", tint: Color.purple)
                    }
                }
            }

            Spacer(minLength: 4)

            Image(systemName: activeState == nil ? "chevron.right" : "arrow.up.forward.app")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(activeState == nil ? AppTheme.textMuted : AppTheme.accentGreen)
        }
        .padding(14)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(activeState != nil ? AppTheme.accentGreen.opacity(0.4) : AppTheme.border, lineWidth: 1)
        )
        .contentShape(Rectangle())
    }
}
