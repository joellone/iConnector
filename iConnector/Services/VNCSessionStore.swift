import Foundation
import CoreGraphics
import Observation
import Citadel
import NIO
import NIOCore
import NIOSSH
import NIOTransportServices

enum VNCTunnelChoice: Equatable, Hashable, Sendable {
    /// 自动：优先复用当前已连接的 SSH 会话（direct-tcpip），无 SSH 会话时走内置 Tailscale
    case auto
    /// 经由指定已连接的 SSH 会话建立 direct-tcpip 隧道
    case sshSession(UUID)
    /// 仅经由内置 Tailscale（tsnet）直连
    case tsnetOnly
}

enum VNCConnectionState: Equatable {
    case idle
    case connecting(String)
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
        case .connecting(let step): return step
        case .connected: return "已连接"
        case .disconnected(let reason):
            if let reason, !reason.isEmpty { return "已断开：\(reason)" }
            return "已断开"
        case .failed(let msg): return "连接失败：\(msg)"
        }
    }
}

struct VNCConnectProfile: Sendable {
    let id: UUID
    let name: String
    let host: String
    let port: Int
    let password: String
    let tunnelChoice: VNCTunnelChoice
    let viewOnly: Bool
}

@MainActor
@Observable
final class VNCSessionManager {
    private(set) var state: VNCConnectionState = .idle
    private(set) var desktopName: String = ""
    private(set) var framebufferWidth: Int = 0
    private(set) var framebufferHeight: Int = 0
    private(set) var currentImage: CGImage?
    private(set) var frameRevision: UInt64 = 0
    private(set) var tunnelLabel: String = ""
    private(set) var tunnelPeerHost: String = ""
    private(set) var remoteClipboard: String = ""
    private(set) var totalBytesReceived: Int64 = 0

    var cursorX: Double = 0
    var cursorY: Double = 0
    var viewOnly: Bool = false

    private let nioGroup = NIOTSEventLoopGroup(loopCount: 1)
    private var activeChannel: Channel?
    private var rfbHandler: RFBChannelHandler?
    private var activeTsnetForwardID: Int64?
    private var connectTask: Task<Void, Never>?
    private var lastProfile: VNCConnectProfile?
    private weak var lastSessionStore: SessionStore?
    private var activeButtonMask: UInt8 = 0

    func connect(profile: VNCConnectProfile, sessionStore: SessionStore) {
        disconnect(resetImage: false)
        lastProfile = profile
        lastSessionStore = sessionStore
        viewOnly = profile.viewOnly
        desktopName = profile.name
        totalBytesReceived = 0
        state = .connecting("正在建立加密隧道...")

        connectTask = Task { [weak self] in
            guard let self else { return }
            await self.runConnect(profile: profile, sessionStore: sessionStore)
        }
    }

    func reconnect() {
        guard let lastProfile, let lastSessionStore else { return }
        connect(profile: lastProfile, sessionStore: lastSessionStore)
    }

    func disconnect(resetImage: Bool = false) {
        connectTask?.cancel()
        connectTask = nil

        let ch = activeChannel
        activeChannel = nil
        rfbHandler = nil
        if let ch {
            ch.close(promise: nil)
        }

        if let fwdID = activeTsnetForwardID {
            activeTsnetForwardID = nil
            EmbeddedTailscaleManager.shared.closeForward(id: fwdID)
        }

        if resetImage {
            currentImage = nil
            framebufferWidth = 0
            framebufferHeight = 0
        }
        activeButtonMask = 0
        if state.isConnected || state.isConnecting {
            state = .disconnected(nil)
        }
    }

    private func runConnect(profile: VNCConnectProfile, sessionStore: SessionStore) async {
        let callbacks = RFBChannelHandler.Callbacks(
            onConnected: { [weak self] name, width, height in
                Task { @MainActor in
                    guard let self else { return }
                    self.desktopName = name
                    self.framebufferWidth = width
                    self.framebufferHeight = height
                    if self.cursorX == 0 && self.cursorY == 0 {
                        self.cursorX = Double(width) / 2.0
                        self.cursorY = Double(height) / 2.0
                    }
                    self.state = .connected
                }
            },
            onFrameUpdated: { [weak self] image, width, height, totalBytes in
                Task { @MainActor in
                    guard let self else { return }
                    self.framebufferWidth = width
                    self.framebufferHeight = height
                    self.currentImage = image
                    self.totalBytesReceived = totalBytes
                    self.frameRevision &+= 1
                }
            },
            onRemoteClipboard: { [weak self] text in
                Task { @MainActor in
                    self?.remoteClipboard = text
                }
            },
            onDisconnected: { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    self.activeChannel = nil
                    self.rfbHandler = nil
                    if let fwdID = self.activeTsnetForwardID {
                        self.activeTsnetForwardID = nil
                        EmbeddedTailscaleManager.shared.closeForward(id: fwdID)
                    }
                    if let error {
                        self.state = .failed(error.localizedDescription)
                    } else if self.state.isConnected {
                        self.state = .disconnected("远端已关闭连接")
                    } else if self.state.isConnecting {
                        self.state = .failed("VNC 握手未完成即被关闭，请确认目标端口正在运行 VNC 服务")
                    }
                }
            }
        )

        let handler = RFBChannelHandler(password: profile.password, callbacks: callbacks)

        do {
            // 1. 解析是否优先使用已连接的 SSH 会话（direct-tcpip）
            let resolvedSSH: (alias: String, hostname: String, client: SSHClient)? = {
                switch profile.tunnelChoice {
                case .tsnetOnly:
                    return nil
                case .sshSession(let hostID):
                    if let rec = sessionStore.sessions.first(where: { $0.hostID == hostID }),
                       let client = rec.manager.activeSSHClient {
                        return (rec.alias, rec.hostname, client)
                    }
                    return nil
                case .auto:
                    if let rec = sessionStore.sessions.first(where: { $0.manager.activeSSHClient != nil }),
                       let client = rec.manager.activeSSHClient {
                        return (rec.alias, rec.hostname, client)
                    }
                    return nil
                }
            }()

            if case .sshSession = profile.tunnelChoice, resolvedSSH == nil {
                state = .failed("指定的 SSH 会话尚未连接，请先在「主机」页面连接该 SSH 主机")
                return
            }

            if let ssh = resolvedSSH {
                tunnelLabel = "SSH·\(ssh.alias) → \(profile.host):\(profile.port)"
                tunnelPeerHost = ssh.hostname
                state = .connecting("正在通过 SSH（\(ssh.alias)）建立 VNC 隧道...")

                let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                let settings = SSHChannelType.DirectTCPIP(
                    targetHost: profile.host,
                    targetPort: profile.port,
                    originatorAddress: originator
                )
                let channel = try await ssh.client.createDirectTCPIPChannel(using: settings) { ch in
                    ch.pipeline.addHandler(handler)
                }
                guard !Task.isCancelled else {
                    channel.close(promise: nil)
                    return
                }
                self.activeChannel = channel
                self.rfbHandler = handler
                self.state = .connecting("隧道已通，正在进行 RFB 握手...")
                return
            }

            // 2. 无可用 SSH 会话（或用户选了仅内置 Tailscale）时，走内置 Tailscale 或直连
            var connectHost = profile.host
            var connectPort = profile.port

            if EmbeddedTailscaleManager.shared.isEnabled && Self.shouldUseTsnet(host: profile.host) {
                tunnelLabel = "TS → \(profile.host):\(profile.port)"
                tunnelPeerHost = profile.host
                state = .connecting("正在通过内置 Tailscale 拨号 \(profile.host):\(profile.port)...")
                let fwd = try await EmbeddedTailscaleManager.shared.openForward(host: profile.host, port: profile.port)
                guard !Task.isCancelled else {
                    EmbeddedTailscaleManager.shared.closeForward(id: fwd.id)
                    return
                }
                self.activeTsnetForwardID = fwd.id
                connectHost = "127.0.0.1"
                connectPort = fwd.localPort
            } else {
                tunnelLabel = "直连 → \(profile.host):\(profile.port)"
                state = .connecting("正在直连 \(profile.host):\(profile.port)...")
            }

            let bootstrap = NIOTSConnectionBootstrap(group: nioGroup)
                .connectTimeout(.seconds(12))
                .channelInitializer { ch in
                    ch.pipeline.addHandler(handler)
                }

            let channel = try await bootstrap.connect(host: connectHost, port: connectPort).get()
            guard !Task.isCancelled else {
                channel.close(promise: nil)
                return
            }
            self.activeChannel = channel
            self.rfbHandler = handler
            self.state = .connecting("已连上端口，正在进行 RFB 握手...")
        } catch {
            if !Task.isCancelled {
                if let fwdID = activeTsnetForwardID {
                    activeTsnetForwardID = nil
                    EmbeddedTailscaleManager.shared.closeForward(id: fwdID)
                }
                state = .failed(error.localizedDescription)
            }
        }
    }

    private static func shouldUseTsnet(host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" {
            return false
        }
        return lower.hasPrefix("100.")
            || lower.hasSuffix(".ts.net")
            || !lower.contains(".")
            || lower.hasPrefix("192.168.")
            || lower.hasPrefix("10.")
            || lower.hasPrefix("172.")
    }

    // MARK: - Pointer & Keyboard Input

    func moveCursor(toX x: Double, y: Double) {
        guard framebufferWidth > 0, framebufferHeight > 0 else { return }
        cursorX = max(0, min(Double(framebufferWidth - 1), x))
        cursorY = max(0, min(Double(framebufferHeight - 1), y))
        guard !viewOnly else { return }
        rfbHandler?.sendPointerEvent(x: Int(cursorX.rounded()), y: Int(cursorY.rounded()), buttonMask: activeButtonMask)
    }

    func moveCursorBy(dx: Double, dy: Double) {
        moveCursor(toX: cursorX + dx, y: cursorY + dy)
    }

    func setLeftButtonDown(_ down: Bool) {
        guard !viewOnly else { return }
        if down {
            activeButtonMask |= 0x01
        } else {
            activeButtonMask &= ~0x01
        }
        rfbHandler?.sendPointerEvent(x: Int(cursorX.rounded()), y: Int(cursorY.rounded()), buttonMask: activeButtonMask)
    }

    func clickButton(mask: UInt8, atX: Double? = nil, atY: Double? = nil) {
        guard !viewOnly else { return }
        if let atX, let atY {
            moveCursor(toX: atX, y: atY)
        }
        let ix = Int(cursorX.rounded())
        let iy = Int(cursorY.rounded())
        rfbHandler?.sendPointerEvent(x: ix, y: iy, buttonMask: activeButtonMask | mask)
        rfbHandler?.sendPointerEvent(x: ix, y: iy, buttonMask: activeButtonMask & ~mask)
    }

    func sendWheel(up: Bool, steps: Int = 1) {
        guard !viewOnly else { return }
        let mask: UInt8 = up ? 0x08 : 0x10
        let ix = Int(cursorX.rounded())
        let iy = Int(cursorY.rounded())
        for _ in 0..<max(1, steps) {
            rfbHandler?.sendPointerEvent(x: ix, y: iy, buttonMask: activeButtonMask | mask)
            rfbHandler?.sendPointerEvent(x: ix, y: iy, buttonMask: activeButtonMask)
        }
    }

    func sendKeyPress(_ keysym: UInt32, modifiers: [UInt32] = []) {
        guard !viewOnly else { return }
        for mod in modifiers {
            rfbHandler?.sendKeyEvent(keysym: mod, down: true)
        }
        rfbHandler?.sendKeyEvent(keysym: keysym, down: true)
        rfbHandler?.sendKeyEvent(keysym: keysym, down: false)
        for mod in modifiers.reversed() {
            rfbHandler?.sendKeyEvent(keysym: mod, down: false)
        }
    }

    func sendText(_ text: String, modifiers: [UInt32] = []) {
        guard !viewOnly, !text.isEmpty else { return }
        for scalar in text.unicodeScalars {
            guard let sym = X11KeySym.keysym(for: scalar) else { continue }
            sendKeyPress(sym, modifiers: modifiers)
        }
    }

    func sendClipboardToRemote(_ text: String) {
        guard !viewOnly, !text.isEmpty else { return }
        rfbHandler?.sendClientCutText(text)
    }

    func requestFullRefresh() {
        rfbHandler?.requestFullRefresh()
    }
}

@MainActor
@Observable
final class VNCSessionRecord: Identifiable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var tunnelChoice: VNCTunnelChoice
    let manager: VNCSessionManager

    init(profile: VNCConnectProfile, sessionStore: SessionStore) {
        self.id = profile.id
        self.name = profile.name
        self.host = profile.host
        self.port = profile.port
        self.tunnelChoice = profile.tunnelChoice
        let mgr = VNCSessionManager()
        self.manager = mgr
        mgr.connect(profile: profile, sessionStore: sessionStore)
    }

    var subtitle: String {
        "\(host):\(port)"
    }
}

@MainActor
@Observable
final class VNCSessionStore {
    private(set) var sessions: [VNCSessionRecord] = []

    func openOrReuseSession(profile: VNCConnectProfile, sessionStore: SessionStore) -> VNCSessionRecord {
        if let existing = sessions.first(where: { $0.id == profile.id }) {
            existing.name = profile.name
            existing.host = profile.host
            existing.port = profile.port
            existing.tunnelChoice = profile.tunnelChoice
            if !existing.manager.state.isConnected && !existing.manager.state.isConnecting {
                existing.manager.connect(profile: profile, sessionStore: sessionStore)
            }
            return existing
        }
        let rec = VNCSessionRecord(profile: profile, sessionStore: sessionStore)
        sessions.insert(rec, at: 0)
        return rec
    }

    func closeSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: idx)
        removed.manager.disconnect(resetImage: true)
    }

    func closeAllSessions() {
        let all = sessions
        sessions.removeAll()
        for s in all {
            s.manager.disconnect(resetImage: true)
        }
    }
}
