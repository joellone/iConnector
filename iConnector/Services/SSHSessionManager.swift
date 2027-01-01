import Foundation
import Observation
import Citadel
import Crypto
import NIO
import NIOCore
import NIOSSH
import NIOTransportServices
import Network

enum SSHConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case disconnected(String?)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var statusText: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "连接中..."
        case .connected: return "已连接"
        case .disconnected(let reason):
            if let reason, !reason.isEmpty { return "已断开：\(reason)" }
            return "已断开"
        case .failed(let message):
            return "连接失败：\(message)"
        }
    }
}

struct SSHConnectProfile: Sendable {
    let hostID: UUID
    let alias: String
    let hostname: String
    let port: Int
    let username: String
    let authType: SSHAuthType
    let sshKeyID: UUID?
    let keepAliveInterval: Int
    let autoCommand: String
    let isResolutionLocked: Bool
    let initialCols: Int
    let initialRows: Int
}

/// 将 Swift Concurrency Task 固定调度到指定 NIO EventLoop，
/// 满足 Citadel `SSHClient.connect(on:settings:)` 内部 `pipeline.syncOperations` 的 EventLoop 线程要求。
private final class EventLoopTaskExecutor: TaskExecutor, @unchecked Sendable {
    let eventLoop: EventLoop

    init(eventLoop: EventLoop) {
        self.eventLoop = eventLoop
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let unownedJob = UnownedJob(job)
        eventLoop.execute {
            unownedJob.runSynchronously(on: self.asUnownedTaskExecutor())
        }
    }
}

@MainActor
@Observable
final class SSHSessionManager {
    private(set) var state: SSHConnectionState = .idle
    private(set) var currentCols: Int = 100
    private(set) var currentRows: Int = 40
    private(set) var isResolutionLocked: Bool = true
    private(set) var isSilentReconnecting: Bool = false
    private(set) var connectionHint: String = ""
    private(set) var pendingPromptCount: Int = 0

    var onOutputBytes: (([UInt8]) -> Void)?

    private struct QueuedPrompt {
        let text: String
        let useBracketedPaste: Bool
        let appendEnter: Bool
    }

    private var client: SSHClient?
    private var stdinWriter: TTYStdinWriter?

    /// 当前已连通且可用于 `direct-tcpip` 端口转发的 SSH 客户端（供内置浏览器复用）
    var activeSSHClient: SSHClient? {
        guard state.isConnected, let client, client.isConnected else { return nil }
        return client
    }
    private var sessionTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var lastProfile: SSHConnectProfile?
    private var lastSentSize: (cols: Int, rows: Int)?
    private var activeTsnetForwardID: Int64?
    private var pendingPrompts: [QueuedPrompt] = []

    func connect(profile: SSHConnectProfile, silent: Bool = false) {
        cancelRunningTasks(markDisconnected: false)
        lastProfile = profile
        isResolutionLocked = profile.isResolutionLocked
        currentCols = max(20, profile.initialCols)
        currentRows = max(10, profile.initialRows)
        lastSentSize = (currentCols, currentRows)
        isSilentReconnecting = silent
        connectionHint = silent ? "自动重连中..." : "正在连接..."
        state = .connecting

        sessionTask = Task { [weak self] in
            guard let self else { return }
            await self.runSession(profile: profile, silent: silent)
        }
    }

    func reconnect(silent: Bool = false) {
        guard let profile = lastProfile else { return }
        let updated = SSHConnectProfile(
            hostID: profile.hostID,
            alias: profile.alias,
            hostname: profile.hostname,
            port: profile.port,
            username: profile.username,
            authType: profile.authType,
            sshKeyID: profile.sshKeyID,
            keepAliveInterval: profile.keepAliveInterval,
            autoCommand: profile.autoCommand,
            isResolutionLocked: isResolutionLocked,
            initialCols: currentCols,
            initialRows: currentRows
        )
        connect(profile: updated, silent: silent)
    }

    func disconnect() {
        pendingPrompts.removeAll()
        pendingPromptCount = 0
        isSilentReconnecting = false
        connectionHint = ""
        cancelRunningTasks(markDisconnected: true)
    }

    /// 切回前台时调用：检测连接是否已断开或进入“僵尸半开态”，必要时静默无缝重连。
    func probeAndRecoverIfNeeded(backgroundElapsed: TimeInterval) {
        guard lastProfile != nil else { return }

        switch state {
        case .connecting:
            return
        case .disconnected, .failed:
            reconnect(silent: true)
            return
        case .idle:
            return
        case .connected:
            guard let activeClient = client, activeClient.isConnected, stdinWriter != nil else {
                reconnect(silent: true)
                return
            }
            // 短暂切出去（< 15s）且后台保活正常，无需额外探活
            guard backgroundElapsed >= 15 else { return }

            probeTask?.cancel()
            probeTask = Task { [weak self] in
                guard let self else { return }
                let alive = await Self.probeSSHClientAlive(activeClient, timeoutSeconds: 3)
                guard !Task.isCancelled else { return }
                if !alive {
                    self.reconnect(silent: true)
                }
            }
        }
    }

    private func cancelRunningTasks(markDisconnected: Bool) {
        probeTask?.cancel()
        probeTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        stdinWriter = nil

        if let fwdID = activeTsnetForwardID {
            activeTsnetForwardID = nil
            EmbeddedTailscaleManager.shared.closeForward(id: fwdID)
        }
        let activeClient = client
        client = nil
        if let activeClient {
            Task.detached {
                try? await activeClient.close()
            }
        }
        if markDisconnected && (state.isConnected || state == .connecting) {
            state = .disconnected("已手动断开")
        }
    }

    func sendRawBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        guard let writer = stdinWriter else {
            if case .disconnected = state { reconnect(silent: true) }
            return
        }
        let buffer = ByteBuffer(bytes: bytes)
        Task.detached {
            try? await writer.write(buffer)
        }
    }

    func sendRawString(_ text: String) {
        sendRawBytes(Array(text.utf8))
    }

    /// 专为 AI Agent（如 Antigravity）优化的文本发送方法：
    /// 使用原生输入法编辑完整中文/多行 Prompt 后一次性发送；
    /// 若正处于断线或自动重连中，自动暂存排队并在重连就绪瞬间发出。
    func sendComposedPrompt(
        _ text: String,
        useBracketedPaste: Bool = true,
        appendEnter: Bool = true
    ) {
        guard let writer = stdinWriter, state.isConnected else {
            pendingPrompts.append(QueuedPrompt(
                text: text,
                useBracketedPaste: useBracketedPaste,
                appendEnter: appendEnter
            ))
            pendingPromptCount = pendingPrompts.count
            if !state.isConnecting {
                reconnect(silent: true)
            }
            return
        }

        writePrompt(
            QueuedPrompt(text: text, useBracketedPaste: useBracketedPaste, appendEnter: appendEnter),
            to: writer
        )
    }

    private func writePrompt(_ prompt: QueuedPrompt, to writer: TTYStdinWriter) {
        let normalized = prompt.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        Task.detached {
            if !normalized.isEmpty {
                if prompt.useBracketedPaste && normalized.contains("\n") {
                    let payload = "\u{1B}[200~" + normalized + "\u{1B}[201~"
                    try? await writer.write(ByteBuffer(string: payload))
                } else {
                    try? await writer.write(ByteBuffer(string: normalized))
                }
            }
            if prompt.appendEnter {
                if !normalized.isEmpty {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                try? await writer.write(ByteBuffer(bytes: [0x0D]))
            }
        }
    }

    private func flushPendingPrompts(afterAutoCommand: Bool) {
        guard !pendingPrompts.isEmpty, let writer = stdinWriter else { return }
        let queued = pendingPrompts
        pendingPrompts.removeAll()
        pendingPromptCount = 0

        Task { @MainActor in
            if afterAutoCommand {
                try? await Task.sleep(for: .milliseconds(700))
            }
            for item in queued {
                self.writePrompt(item, to: writer)
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    /// 仅在非锁定模式下发送 SIGWINCH / window-change，彻底杜绝 Agent 重连或弹键盘时反复刷屏。
    func requestResizeIfAllowed(cols: Int, rows: Int) {
        guard !isResolutionLocked else { return }
        guard cols >= 20, rows >= 10 else { return }
        if let last = lastSentSize, last.cols == cols && last.rows == rows {
            return
        }
        currentCols = cols
        currentRows = rows
        lastSentSize = (cols, rows)

        guard let writer = stdinWriter else { return }
        Task.detached {
            try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
        }
    }

    /// 强制手动同步一次 PTY 尺寸（供用户主动在菜单里点“同步尺寸”时使用）。
    func forceSyncSize(cols: Int, rows: Int) {
        guard cols >= 20, rows >= 10 else { return }
        currentCols = cols
        currentRows = rows
        lastSentSize = (cols, rows)
        guard let writer = stdinWriter else { return }
        Task.detached {
            try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
        }
    }

    // MARK: - Private Connection Lifecycle

    private enum PreparedCredential: Sendable {
        case ed25519(username: String, key: Curve25519.Signing.PrivateKey)
        case rsa(username: String, key: String, passphrase: Data?)
        case password(username: String, password: String)

        func makeAuthMethod() -> SSHAuthenticationMethod {
            switch self {
            case .ed25519(let username, let key):
                return .ed25519(username: username, privateKey: key)
            case .rsa(let username, let keyString, let passphrase):
                if let rsaKey = try? Insecure.RSA.PrivateKey(sshRsa: keyString, decryptionKey: passphrase) {
                    return .rsa(username: username, privateKey: rsaKey)
                }
                return .passwordBased(username: username, password: "")
            case .password(let username, let password):
                return .passwordBased(username: username, password: password)
            }
        }
    }

    private func runSession(profile: SSHConnectProfile, silent: Bool) async {
        do {
            let credential = try prepareCredential(for: profile)
            let targetCols = max(20, profile.initialCols)
            let targetRows = max(10, profile.initialRows)

            var dialHost = profile.hostname
            var dialPort = profile.port

            let useEmbeddedTsnet = EmbeddedTailscaleManager.shared.isEnabled && Self.shouldRouteViaEmbeddedTailscale(hostname: profile.hostname)
            if useEmbeddedTsnet {
                connectionHint = silent ? "正在恢复 Tailscale 隧道..." : "1/2 拨通 Tailscale..."
                if !silent {
                    emitLocalNotice("1/2 正在通过内置 Tailscale (tsnet) 拨通 \(profile.hostname):\(profile.port)...\r\n")
                }
                let forward = try await EmbeddedTailscaleManager.shared.openForward(
                    host: profile.hostname,
                    port: profile.port
                )
                self.activeTsnetForwardID = forward.id
                dialHost = "127.0.0.1"
                dialPort = forward.localPort
                connectionHint = silent ? "正在恢复 SSH 会话..." : "2/2 SSH 密钥握手..."
                if !silent {
                    emitLocalNotice("2/2 Tailscale 隧道已打通，正在进行 SSH 密钥握手 (\(targetCols)×\(targetRows))...\r\n")
                }
            } else {
                connectionHint = silent ? "正在恢复 SSH 会话..." : "正在连接..."
                if !silent {
                    emitLocalNotice("正在通过系统网络栈连接 \(profile.username)@\(profile.hostname):\(profile.port) (\(targetCols)×\(targetRows))...\r\n")
                }
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = max(10, profile.keepAliveInterval)
            tcpOptions.keepaliveInterval = 10
            tcpOptions.keepaliveCount = 6

            let bootstrap = NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton)
                .connectTimeout(.seconds(20))
                .channelOption(ChannelOptions.autoRead, value: false)
                .tcpOptions(tcpOptions)

            let channel = try await bootstrap.connect(host: dialHost, port: dialPort).get()

            var settings = SSHClientSettings(
                host: profile.hostname,
                port: profile.port,
                authenticationMethod: { credential.makeAuthMethod() },
                hostKeyValidator: .acceptAnything()
            )
            settings.algorithms = .all
            settings.connectTimeout = .seconds(20)

            let sshClient = try await Self.attachSSHClient(on: channel, settings: settings)
            self.client = sshClient

            if Task.isCancelled {
                try? await sshClient.close()
                return
            }

            sshClient.onDisconnect { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.state.isConnected {
                        self.stdinWriter = nil
                        self.heartbeatTask?.cancel()
                        self.heartbeatTask = nil
                        self.state = .disconnected("远端连接已关闭")
                    }
                }
            }

            let ptyRequest = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: "xterm-256color",
                terminalCharacterWidth: targetCols,
                terminalRowHeight: targetRows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                terminalModes: .init([
                    .ECHO: 1,
                    .VERASE: 0x7F
                ])
            )

            try await sshClient.withPTY(ptyRequest) { inbound, outbound in
                await MainActor.run {
                    self.stdinWriter = outbound
                    self.isSilentReconnecting = false
                    self.connectionHint = ""
                    self.state = .connected
                    self.startBackgroundHeartbeat(client: sshClient, intervalSeconds: max(20, profile.keepAliveInterval))
                }

                let trimmedAutoCmd = profile.autoCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedAutoCmd.isEmpty {
                    Task.detached {
                        try? await Task.sleep(for: .milliseconds(350))
                        try? await outbound.write(ByteBuffer(string: trimmedAutoCmd + "\r"))
                    }
                }

                await MainActor.run {
                    self.flushPendingPrompts(afterAutoCommand: !trimmedAutoCmd.isEmpty)
                }

                for try await output in inbound {
                    if Task.isCancelled { break }
                    let buffer: ByteBuffer
                    switch output {
                    case .stdout(let out): buffer = out
                    case .stderr(let err): buffer = err
                    }
                    if let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes), !bytes.isEmpty {
                        await MainActor.run {
                            self.onOutputBytes?(bytes)
                        }
                    }
                }
            }

            if !Task.isCancelled {
                stdinWriter = nil
                heartbeatTask?.cancel()
                heartbeatTask = nil
                isSilentReconnecting = false
                connectionHint = ""
                if let fwdID = activeTsnetForwardID {
                    activeTsnetForwardID = nil
                    EmbeddedTailscaleManager.shared.closeForward(id: fwdID)
                }
                state = .disconnected("会话已结束")
            }
        } catch is CancellationError {
            // 手动断开或重连触发的取消
        } catch {
            stdinWriter = nil
            heartbeatTask?.cancel()
            heartbeatTask = nil
            isSilentReconnecting = false
            connectionHint = ""
            if let fwdID = activeTsnetForwardID {
                activeTsnetForwardID = nil
                EmbeddedTailscaleManager.shared.closeForward(id: fwdID)
            }
            let friendly = describeError(error, profile: profile)
            if !silent {
                emitLocalNotice("\r\n\u{1B}[31m[连接错误] \(friendly)\u{1B}[0m\r\n")
            }
            state = .failed(friendly)
        }
    }

    private func startBackgroundHeartbeat(client: SSHClient, intervalSeconds: Int) {
        heartbeatTask?.cancel()
        let interval = max(25, intervalSeconds)
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, self.state.isConnected else { return }
                // 仅在开启后台保活期间发送极轻量的 SSH 协议探活，防止 NAT / DERP 中继空闲回收连接
                if BackgroundKeepAliveManager.shared.isKeepingAliveInBackground {
                    let alive = await Self.probeSSHClientAlive(client, timeoutSeconds: 5)
                    if !alive && !Task.isCancelled && self.state.isConnected {
                        self.state = .disconnected("后台连接已中断")
                        return
                    }
                }
            }
        }
    }

    /// 独立的轻量 SSH 探活（不占用或干扰当前交互式 PTY 终端画面）。
    private nonisolated static func probeSSHClientAlive(_ client: SSHClient, timeoutSeconds: Int) async -> Bool {
        guard client.isConnected else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    _ = try await client.executeCommand("true", maxResponseSize: 1024)
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private static func shouldRouteViaEmbeddedTailscale(hostname: String) -> Bool {
        let lower = hostname.lowercased()
        // Tailscale CGNAT 网段、.ts.net MagicDNS、无点号短主机名，以及常见的 Tailnet 子网路由私网地址
        if lower.hasPrefix("100.")
            || lower.hasSuffix(".ts.net")
            || !lower.contains(".")
            || lower.hasPrefix("192.168.")
            || lower.hasPrefix("10.")
            || lower.hasPrefix("172.") {
            return true
        }
        return false
    }

    nonisolated private static func attachSSHClient(
        on channel: Channel,
        settings: SSHClientSettings
    ) async throws -> SSHClient {
        try await withTaskExecutorPreference(EventLoopTaskExecutor(eventLoop: channel.eventLoop)) {
            channel.eventLoop.execute {
                _ = channel.setOption(ChannelOptions.autoRead, value: true)
                channel.read()
            }
            return try await SSHClient.connect(on: channel, settings: settings)
        }
    }

    private func prepareCredential(for profile: SSHConnectProfile) throws -> PreparedCredential {
        switch profile.authType {
        case .privateKey:
            guard let keyID = profile.sshKeyID,
                  let rawKey = KeychainService.shared.loadPrivateKey(keyID: keyID) else {
                throw SSHKeyServiceError.parseFailed("未选择或未找到对应的 SSH 私钥，请先在“私钥库”中导入。")
            }
            let passphrase = KeychainService.shared.loadKeyPassphrase(keyID: keyID)
            let normalized = SSHKeyService.normalizeKeyText(rawKey)
            let detectedType = try SSHKeyDetection.detectPrivateKeyType(from: normalized)
            let passphraseData = (passphrase?.isEmpty == false) ? passphrase?.data(using: .utf8) : nil

            switch detectedType {
            case .ed25519:
                let key = try Curve25519.Signing.PrivateKey(sshEd25519: normalized, decryptionKey: passphraseData)
                return .ed25519(username: profile.username, key: key)
            case .rsa:
                _ = try Insecure.RSA.PrivateKey(sshRsa: normalized, decryptionKey: passphraseData)
                return .rsa(username: profile.username, key: normalized, passphrase: passphraseData)
            default:
                throw SSHKeyServiceError.unsupportedKeyFormat(detectedType.description)
            }
        case .password:
            let password = KeychainService.shared.loadHostPassword(hostID: profile.hostID) ?? ""
            return .password(username: profile.username, password: password)
        }
    }

    private func emitLocalNotice(_ text: String) {
        onOutputBytes?(Array(text.utf8))
    }

    private func describeError(_ error: Error, profile: SSHConnectProfile) -> String {
        if let channelError = error as? ChannelError {
            switch channelError {
            case .connectTimeout:
                return "SSH 握手超时（网络/DERP 延迟偏高），请点「一键重连」重试，或检查当前网络。"
            default:
                return "底层通道错误：\(channelError)"
            }
        }
        let raw = error.localizedDescription
        if raw.localizedCaseInsensitiveContains("timed out") || raw.localizedCaseInsensitiveContains("timeout") {
            return "连接超时，请确认 Tailscale 已在线且 \(profile.hostname):\(profile.port) 可达。"
        }
        return raw
    }
}
