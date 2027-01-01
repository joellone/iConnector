import SwiftUI
import SwiftData

struct VNCListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(SessionStore.self) private var sessionStore
    @Environment(VNCSessionStore.self) private var vncStore
    @Environment(BrowserController.self) private var browser
    @Query(sort: \VNCBookmark.createdAt, order: .reverse) private var bookmarks: [VNCBookmark]

    @State private var tsManager = EmbeddedTailscaleManager.shared
    @State private var quickHost = "127.0.0.1"
    @State private var quickPortText = "5901"
    @State private var quickPassword = ""
    @State private var quickName = ""
    @State private var selectedTunnel: VNCTunnelChoice = .auto

    @State private var presentedSession: VNCSessionRecord?
    @State private var editingBookmark: VNCBookmark?
    @State private var toastMessage: String?

    private let quickPorts = [5900, 5901, 5902, 5903]

    private var connectedSSHSessions: [TerminalSessionRecord] {
        sessionStore.sessions.filter { $0.manager.activeSSHClient != nil }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    tunnelStatusCard

                    if !vncStore.sessions.isEmpty {
                        activeVNCSessionsSection
                    }

                    quickConnectCard

                    if !bookmarks.isEmpty {
                        savedBookmarksSection
                    }
                }
                .padding(16)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("VNC 桌面")
            .navigationBarTitleDisplayMode(.large)
            .overlay(alignment: .bottom) {
                if let toast = toastMessage {
                    Text(toast)
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(AppTheme.accentGreen, in: Capsule())
                        .padding(.bottom, 16)
                        .transition(.opacity)
                }
            }
            .fullScreenCover(item: $presentedSession) { rec in
                VNCSessionView(session: rec) {
                    vncStore.closeSession(id: rec.id)
                }
            }
            .sheet(item: $editingBookmark) { bm in
                VNCBookmarkEditorSheet(bookmark: bm, connectedSessions: connectedSSHSessions)
            }
            .onAppear {
                tsManager.startIfEnabled()
            }
        }
    }

    // MARK: - 顶部隧道状态卡

    private var tunnelStatusCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill((connectedSSHSessions.isEmpty ? AppTheme.accentBlue : AppTheme.accentGreen).opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: "display")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(connectedSSHSessions.isEmpty ? AppTheme.accentBlue : AppTheme.accentGreen)
            }

            VStack(alignment: .leading, spacing: 3) {
                if let firstSSH = connectedSSHSessions.first {
                    Text("SSH 隧道已就绪：\(firstSSH.alias)")
                        .font(.subheadline.bold())
                        .foregroundStyle(AppTheme.accentGreen)
                    Text("可直接通过已连接的 SSH 隧道（direct-tcpip）连到目标机的 127.0.0.1 或内网 VNC 端口")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                } else {
                    Text("内置 Tailscale：\(tsManager.shortStatusLabel)")
                        .font(.subheadline.bold())
                        .foregroundStyle(AppTheme.textPrimary)
                    Text("可直接通过内置 TS 连 VNC，或先去「主机」连上 SSH 再走 SSH 隧道")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                }
            }

            Spacer()

            if connectedSSHSessions.isEmpty {
                Button("连 SSH") {
                    browser.selectedMainTab = .hosts
                }
                .font(.caption.bold())
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AppTheme.accentGreen, in: Capsule())
            }
        }
        .padding(14)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.border, lineWidth: 1)
        )
    }

    // MARK: - 后台运行中的 VNC 会话

    private var activeVNCSessionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("运行中的 VNC 会话（点按恢复）")
                .font(.subheadline.bold())
                .foregroundStyle(AppTheme.textSecondary)

            ForEach(vncStore.sessions) { rec in
                HStack(spacing: 12) {
                    Circle()
                        .fill(rec.manager.state.isConnected ? AppTheme.accentGreen : AppTheme.accentAmber)
                        .frame(width: 9, height: 9)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(rec.manager.desktopName.isEmpty ? rec.name : rec.manager.desktopName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Text(rec.manager.tunnelLabel.isEmpty ? rec.subtitle : rec.manager.tunnelLabel)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(AppTheme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        vncStore.closeSession(id: rec.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(13)
                .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(AppTheme.accentGreen.opacity(0.4), lineWidth: 1)
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    presentedSession = rec
                }
            }
        }
    }

    // MARK: - 快速连接卡片

    private var quickConnectCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("建立 VNC 通道")
                .font(.subheadline.bold())
                .foregroundStyle(AppTheme.textSecondary)

            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("目标地址")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                        TextField("127.0.0.1 或内网 IP", text: $quickHost)
                            .font(.system(size: 14, design: .monospaced))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("端口")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                        TextField("5901", text: $quickPortText)
                            .font(.system(size: 14, design: .monospaced))
                            .keyboardType(.numberPad)
                            .frame(width: 78)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                // 常用端口快捷选择
                HStack(spacing: 8) {
                    Text("常用端口:")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textMuted)
                    ForEach(quickPorts, id: \.self) { p in
                        let selected = quickPortText == "\(p)"
                        Button(":\(p)") {
                            quickPortText = "\(p)"
                        }
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(selected ? .black : AppTheme.textPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(selected ? AppTheme.accentGreen : AppTheme.surfaceElevated, in: Capsule())
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }

                // 隧道选择
                HStack {
                    Text("隧道通道")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Menu {
                        Button {
                            selectedTunnel = .auto
                        } label: {
                            if selectedTunnel == .auto {
                                Label("自动（优先已连 SSH 隧道）", systemImage: "checkmark")
                            } else {
                                Text("自动（优先已连 SSH 隧道）")
                            }
                        }

                        ForEach(connectedSSHSessions) { rec in
                            Button {
                                selectedTunnel = .sshSession(rec.hostID)
                            } label: {
                                if selectedTunnel == .sshSession(rec.hostID) {
                                    Label("SSH 隧道：\(rec.alias)", systemImage: "checkmark")
                                } else {
                                    Text("SSH 隧道：\(rec.alias)")
                                }
                            }
                        }

                        Button {
                            selectedTunnel = .tsnetOnly
                        } label: {
                            if selectedTunnel == .tsnetOnly {
                                Label("仅内置 Tailscale（tsnet）", systemImage: "checkmark")
                            } else {
                                Text("仅内置 Tailscale（tsnet）")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(tunnelChoiceLabel(selectedTunnel))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(AppTheme.accentGreen)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                SecureField("VNC 密码（若服务端无需密码可留空）", text: $quickPassword)
                    .font(.system(size: 14))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                HStack(spacing: 10) {
                    Button {
                        startQuickConnect()
                    } label: {
                        HStack {
                            Spacer()
                            Label("连接 VNC 桌面", systemImage: "play.fill")
                                .font(.subheadline.bold())
                            Spacer()
                        }
                        .foregroundStyle(.black)
                        .padding(.vertical, 12)
                        .background(AppTheme.accentGreen, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        saveQuickAsBookmark()
                    } label: {
                        Image(systemName: "star.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(AppTheme.accentAmber)
                            .frame(width: 46, height: 44)
                            .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppTheme.border, lineWidth: 1)
            )
        }
    }

    // MARK: - 已保存 VNC 书签

    private var savedBookmarksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("常用 VNC 桌面")
                .font(.subheadline.bold())
                .foregroundStyle(AppTheme.textSecondary)

            ForEach(bookmarks) { bm in
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(AppTheme.accentBlue.opacity(0.16))
                            .frame(width: 38, height: 38)
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 17))
                            .foregroundStyle(AppTheme.accentBlue)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(bm.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Text(bm.addressDisplay)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(AppTheme.textSecondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppTheme.textMuted)
                }
                .padding(13)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(AppTheme.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    connectBookmark(bm)
                }
                .contextMenu {
                    Button {
                        editingBookmark = bm
                    } label: {
                        Label("编辑", systemImage: "pencil")
                    }

                    Button(role: .destructive) {
                        KeychainService.shared.deleteVNCPassword(bookmarkID: bm.id)
                        vncStore.closeSession(id: bm.id)
                        modelContext.delete(bm)
                        try? modelContext.save()
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func tunnelChoiceLabel(_ choice: VNCTunnelChoice) -> String {
        switch choice {
        case .auto:
            if let first = connectedSSHSessions.first {
                return "自动（优先 SSH·\(first.alias)）"
            }
            return "自动（当前走内置 TS）"
        case .sshSession(let id):
            if let rec = connectedSSHSessions.first(where: { $0.hostID == id }) {
                return "SSH 隧道：\(rec.alias)"
            }
            return "指定 SSH（未连接）"
        case .tsnetOnly:
            return "仅内置 Tailscale"
        }
    }

    private func startQuickConnect() {
        let host = quickHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            showToast("请先输入目标地址")
            return
        }
        let port = Int(quickPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5900
        let profile = VNCConnectProfile(
            id: UUID(),
            name: quickName.isEmpty ? "\(host):\(port)" : quickName,
            host: host,
            port: port,
            password: quickPassword,
            tunnelChoice: selectedTunnel,
            viewOnly: false
        )
        let rec = vncStore.openOrReuseSession(profile: profile, sessionStore: sessionStore)
        presentedSession = rec
    }

    private func saveQuickAsBookmark() {
        let host = quickHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            showToast("请先输入目标地址")
            return
        }
        let port = Int(quickPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5900
        var jumpID: UUID?
        if case .sshSession(let id) = selectedTunnel {
            jumpID = id
        }
        let bm = VNCBookmark(
            name: quickName.isEmpty ? "VNC \(host):\(port)" : quickName,
            host: host,
            port: port,
            preferredJumpHostID: jumpID
        )
        modelContext.insert(bm)
        try? modelContext.save()
        if !quickPassword.isEmpty {
            try? KeychainService.shared.saveVNCPassword(quickPassword, bookmarkID: bm.id)
        }
        showToast("已保存到常用 VNC 桌面")
    }

    private func connectBookmark(_ bm: VNCBookmark) {
        bm.lastConnectedAt = Date()
        try? modelContext.save()

        let pwd = KeychainService.shared.loadVNCPassword(bookmarkID: bm.id) ?? ""
        let tunnel: VNCTunnelChoice
        if let jumpID = bm.preferredJumpHostID,
           connectedSSHSessions.contains(where: { $0.hostID == jumpID }) {
            tunnel = .sshSession(jumpID)
        } else {
            tunnel = .auto
        }

        let profile = VNCConnectProfile(
            id: bm.id,
            name: bm.name,
            host: bm.host,
            port: bm.port,
            password: pwd,
            tunnelChoice: tunnel,
            viewOnly: bm.viewOnly
        )
        let rec = vncStore.openOrReuseSession(profile: profile, sessionStore: sessionStore)
        presentedSession = rec
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            toastMessage = text
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if toastMessage == text {
                withAnimation(.easeInOut(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

private struct VNCBookmarkEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var bookmark: VNCBookmark
    let connectedSessions: [TerminalSessionRecord]

    @State private var portText: String = ""
    @State private var passwordText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("名称", text: $bookmark.name)
                    TextField("目标地址（如 127.0.0.1 或内网 IP）", text: $bookmark.host)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("端口（如 5900 / 5901）", text: $portText)
                        .keyboardType(.numberPad)
                }

                Section("认证与选项") {
                    SecureField("VNC 密码（留空表示无密码）", text: $passwordText)
                    Toggle("仅观看模式（禁止触控发送输入）", isOn: $bookmark.viewOnly)
                }
            }
            .navigationTitle("编辑 VNC 书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        bookmark.port = Int(portText) ?? bookmark.port
                        try? KeychainService.shared.saveVNCPassword(passwordText, bookmarkID: bookmark.id)
                        try? modelContext.save()
                        dismiss()
                    }
                }
            }
            .onAppear {
                portText = "\(bookmark.port)"
                passwordText = KeychainService.shared.loadVNCPassword(bookmarkID: bookmark.id) ?? ""
            }
        }
    }
}
