import SwiftUI
import SwiftData

struct TerminalSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(SessionStore.self) private var sessionStore
    @Environment(BrowserController.self) private var browserController

    @Bindable var record: TerminalSessionRecord
    let host: ServerHost?

    @State private var tsManager = EmbeddedTailscaleManager.shared
    @State private var isPingingPeer = false
    @State private var pingBannerText: String?

    private var matchedTsPeer: TsnetPeer? {
        guard tsManager.isEnabled else { return nil }
        return tsManager.peer(matchingHost: record.hostname)
    }

    private var currentTheme: TerminalTheme {
        TerminalTheme.byID(record.themeID)
    }

    var body: some View {
        VStack(spacing: 0) {
            topStatusBar

            if case .disconnected = record.manager.state {
                reconnectBanner(message: record.manager.state.statusText, isError: false)
            } else if case .failed = record.manager.state {
                reconnectBanner(message: record.manager.state.statusText, isError: true)
            }

            ZStack(alignment: .bottom) {
                PersistentTerminalViewContainer(
                    canvasView: record.canvasView,
                    directKeyboardMode: record.directKeyboardMode
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(currentTheme.backgroundColor))

                if record.isInTmuxScrollMode {
                    HStack(spacing: 10) {
                        Image(systemName: "hand.draw.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.accentAmber)
                        Text("tmux 翻页中 · 双指上下滑")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AppTheme.textPrimary)

                        Button {
                            record.exitTmuxScrollMode()
                        } label: {
                            Text("退出 (q)")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(AppTheme.accentGreen, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(AppTheme.accentAmber.opacity(0.45), lineWidth: 1)
                    )
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.18), value: record.isInTmuxScrollMode)

            AgentComposerBar(
                draftText: $record.draftText,
                directKeyboardMode: $record.directKeyboardMode,
                isConnected: record.manager.state.isConnected,
                isReconnecting: record.manager.state.isConnecting,
                pendingPromptCount: record.manager.pendingPromptCount,
                tmuxPrefix: record.tmuxPrefix,
                onSendPrompt: { text in
                    record.sendPromptHandlingTmuxScroll(text)
                },
                onSendRawBytes: { bytes in
                    if bytes == [UInt8(ascii: "q")] || bytes == [0x1B] || bytes == [0x03] {
                        record.canvasView.markTmuxCopyModeExitedExternally()
                    }
                    record.manager.sendRawBytes(bytes)
                },
                onSendTmuxSequence: { bytes in
                    record.manager.sendRawBytes(bytes)
                }
            )
        }
        .background(AppTheme.background.ignoresSafeArea())
        .statusBarHidden(false)
        .onAppear {
            record.canvasView.onOpenLink = { link in
                let targetURL = Self.rewriteLocalhostLinkIfNeeded(link, remoteHost: record.hostname)
                record.detachKeyboardForMinimize()
                browserController.openInBrowserTab(urlString: targetURL)
                dismiss()
            }
        }
        .onChange(of: record.directKeyboardMode) { _, newValue in
            record.setDirectKeyboard(newValue)
        }
        .onDisappear {
            // 仅收起键盘，不关闭 SSH 连接，后台持续保持会话与终端内容
            record.detachKeyboardForMinimize()
        }
    }

    private func triggerPeerPing(_ peer: TsnetPeer) {
        guard !isPingingPeer else { return }
        isPingingPeer = true
        pingBannerText = "正在向 \(peer.hostName) 发送 DISCO 探测并尝试打洞…"
        Task {
            let result = await tsManager.pingPeer(ip: peer.ip)
            pingBannerText = result.summaryText
            isPingingPeer = false
            try? await Task.sleep(for: .seconds(4))
            if pingBannerText == result.summaryText {
                pingBannerText = nil
            }
        }
    }

    private var topStatusBar: some View {
        HStack(spacing: 10) {
            Button {
                // 最小化返回主机列表，会话在后台继续保持
                record.detachKeyboardForMinimize()
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .frame(width: 30, height: 30)
                    .background(AppTheme.surfaceElevated, in: Circle())
            }
            .accessibilityLabel("最小化会话")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if record.manager.state.isConnecting {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(AppTheme.accentAmber)
                    } else {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 8, height: 8)
                    }
                    Text(record.alias)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    BadgePill(
                        "\(record.manager.currentCols)×\(record.manager.currentRows)",
                        icon: record.ptyMode.isLocked ? "lock.fill" : nil,
                        tint: record.ptyMode.isLocked ? AppTheme.accentGreen : AppTheme.accentAmber
                    )
                    if let peer = matchedTsPeer, (peer.isDirectP2P || peer.isActiveTraffic || record.manager.state.isConnected) {
                        Button {
                            triggerPeerPing(peer)
                        } label: {
                            BadgePill(
                                isPingingPeer ? "探测中…" : peer.compactTunnelBadge,
                                icon: peer.isDirectP2P ? "bolt.fill" : "arrow.triangle.branch",
                                tint: peer.isDirectP2P ? AppTheme.accentGreen : AppTheme.accentAmber
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isPingingPeer)
                    }
                }

                Text(
                    pingBannerText ?? (
                        record.manager.state.isConnecting && !record.manager.connectionHint.isEmpty
                            ? record.manager.connectionHint
                            : (matchedTsPeer?.isDirectP2P == true && record.manager.state.isConnected
                                ? "已打洞直连 · \(matchedTsPeer?.curAddr ?? record.connectionSubtitle)"
                                : record.connectionSubtitle)
                    )
                )
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(
                    pingBannerText != nil
                        ? AppTheme.accentBlue
                        : (record.manager.state.isConnecting
                            ? AppTheme.accentAmber
                            : (matchedTsPeer?.isDirectP2P == true && record.manager.state.isConnected
                                ? AppTheme.accentGreen
                                : AppTheme.textSecondary))
                )
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                record.directKeyboardMode.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: record.directKeyboardMode ? "keyboard" : "text.bubble.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text(record.directKeyboardMode ? "直连" : "输入栏")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(record.directKeyboardMode ? AppTheme.accentAmber : AppTheme.accentGreen)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(AppTheme.surfaceElevated, in: Capsule())
            }

            Menu {
                Button {
                    record.detachKeyboardForMinimize()
                    browserController.selectedMainTab = .browser
                    dismiss()
                } label: {
                    Label("打开内置 Tailscale 浏览器", systemImage: "safari")
                }

                Button {
                    record.manager.reconnect()
                } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }

                if record.ptyMode.isLocked {
                    Button {
                        record.canvasView.resetZoomToFitWidth(animated: true)
                    } label: {
                        Label("缩放适应屏幕宽度", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }

                Button {
                    record.manager.sendRawString("tmux attach || tmux new\r")
                } label: {
                    Label("快速执行 tmux attach", systemImage: "rectangle.split.2x1")
                }

                Divider()

                Button {
                    updateFontSize(max(9, record.fontSize - 1))
                } label: {
                    Label("减小字号 (\(Int(record.fontSize))pt)", systemImage: "textformat.size.smaller")
                }

                Button {
                    updateFontSize(min(18, record.fontSize + 1))
                } label: {
                    Label("增大字号 (\(Int(record.fontSize))pt)", systemImage: "textformat.size.larger")
                }

                Menu("tmux 前缀键 (\(record.tmuxPrefix.label))") {
                    ForEach(TmuxPrefixKey.allCases) { key in
                        Button {
                            record.applyTmuxPrefix(key)
                            if let host {
                                host.tmuxPrefix = key
                                try? modelContext.save()
                            }
                        } label: {
                            HStack {
                                Text(key.label)
                                if key == record.tmuxPrefix {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Menu("配色主题") {
                    ForEach(TerminalTheme.all) { theme in
                        Button {
                            record.applyTheme(theme.id)
                            if let host {
                                host.themeID = theme.id
                                try? modelContext.save()
                            }
                        } label: {
                            HStack {
                                Text(theme.name)
                                if theme.id == record.themeID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Divider()

                Button {
                    let dims = record.canvasView.currentGridDimensions()
                    record.manager.forceSyncSize(cols: dims.cols, rows: dims.rows)
                } label: {
                    Label("手动同步一次终端尺寸", systemImage: "aspectratio")
                }

                Button {
                    record.canvasView.feed(bytes: Array("\u{1B}[2J\u{1B}[H".utf8))
                } label: {
                    Label("清空本地屏幕显示", systemImage: "eraser")
                }

                Divider()

                Button(role: .destructive) {
                    sessionStore.closeSession(hostID: record.hostID)
                    dismiss()
                } label: {
                    Label("断开并关闭会话", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(AppTheme.textPrimary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AppTheme.surface)
        .overlay(alignment: .bottom) {
            Divider().overlay(AppTheme.border)
        }
    }

    private func reconnectBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "bolt.slash.fill")
                .font(.system(size: 13))
                .foregroundStyle(isError ? AppTheme.accentRed : AppTheme.accentAmber)

            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(2)

            Spacer()

            Button {
                record.manager.reconnect()
            } label: {
                Text("一键重连")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(AppTheme.accentGreen, in: Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background((isError ? AppTheme.accentRed : AppTheme.accentAmber).opacity(0.16))
    }

    private var statusDotColor: Color {
        switch record.manager.state {
        case .connected: return AppTheme.accentGreen
        case .connecting: return AppTheme.accentAmber
        case .failed: return AppTheme.accentRed
        case .idle, .disconnected: return AppTheme.textMuted
        }
    }

    private static func rewriteLocalhostLinkIfNeeded(_ raw: String, remoteHost: String) -> String {
        guard var components = URLComponents(string: raw),
              let host = components.host?.lowercased(),
              (host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0") else {
            return raw
        }
        components.host = remoteHost
        return components.string ?? raw
    }

    private func updateFontSize(_ newValue: Double) {
        record.applyFontSize(newValue)
        if let host {
            host.fontSize = newValue
            try? modelContext.save()
        }
    }
}
