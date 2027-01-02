import Foundation
import Observation
import TsnetBridge

struct TsnetPeer: Codable, Identifiable, Hashable {
    let hostName: String
    let dnsName: String
    let ip: String
    let os: String
    let online: Bool
    let active: Bool?
    let curAddr: String?
    let relay: String?
    let rxBytes: Int64?
    let txBytes: Int64?

    var id: String { ip }

    /// 是否已打洞建立 P2P 直连（Tailscale CurAddr 非空即表示直接 UDP 隧道已打通）
    var isDirectP2P: Bool {
        guard let curAddr, !curAddr.isEmpty else { return false }
        return true
    }

    var isActiveTraffic: Bool {
        active == true
    }

    /// 紧凑徽章文字（用于终端顶栏 / 主机卡片）
    var compactTunnelBadge: String {
        if isDirectP2P {
            return "直连"
        }
        if let relay, !relay.isEmpty {
            return "DERP·\(relay)"
        }
        return online ? "中继" : "离线"
    }

    /// 详细说明文字（用于设置页设备列表）
    var detailedTunnelText: String {
        if isDirectP2P, let curAddr {
            return "已打洞直连 · \(curAddr)"
        }
        if isActiveTraffic {
            if let relay, !relay.isEmpty {
                return "中继转发 · DERP(\(relay))"
            }
            return "中继转发"
        }
        if online {
            if let relay, !relay.isEmpty {
                return "在线待机 · DERP(\(relay))"
            }
            return "在线待机"
        }
        return "离线"
    }
}

struct TsnetPingResult: Codable, Sendable {
    let direct: Bool
    let endpoint: String?
    let derp: String?
    let latencyMs: Int?
    let error: String?

    var summaryText: String {
        if let error, !error.isEmpty {
            return "探测失败：\(error)"
        }
        let ms = latencyMs ?? 0
        if direct {
            if let ep = endpoint, !ep.isEmpty {
                return "打洞直连 \(ms)ms (\(ep))"
            }
            return "打洞直连 \(ms)ms"
        }
        if let derp, !derp.isEmpty {
            return "DERP(\(derp)) 中继 \(ms)ms"
        }
        return "中继 \(ms)ms"
    }
}

struct TsnetStatusPayload: Codable {
    let state: String
    let authURL: String?
    let selfIP: String?
    let selfRelay: String?
    let hostname: String?
    let tailnetName: String?
    let loginName: String?
    let error: String?
    let peers: [TsnetPeer]?
}

struct TsnetForwardPayload: Codable {
    let id: Int64?
    let port: Int?
    let error: String?
}

struct TsnetSocksProxyPayload: Codable {
    let port: Int?
    let error: String?
}

enum EmbeddedTailscaleError: LocalizedError {
    case needsLogin
    case startFailed(String)
    case timeout
    case forwardFailed(String)

    var errorDescription: String? {
        switch self {
        case .needsLogin:
            return "内置 Tailscale 尚未登录，请先点击首页顶部的「内置 Tailscale」完成一次授权登录。"
        case .startFailed(let msg):
            return "内置 Tailscale 启动失败：\(msg)"
        case .timeout:
            return "内置 Tailscale 连接超时，请检查网络连接或打开「内置 Tailscale」面板查看状态。"
        case .forwardFailed(let msg):
            return "内置 Tailscale 通道建立失败：\(msg)"
        }
    }
}

@MainActor
@Observable
final class EmbeddedTailscaleManager {
    static let shared = EmbeddedTailscaleManager()

    private static let enabledKey = "iconnector.embeddedTailscale.enabled"
    private static let hostnameKey = "iconnector.embeddedTailscale.hostname"

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                startIfEnabled()
            } else {
                stop()
            }
        }
    }

    var nodeHostname: String {
        didSet {
            UserDefaults.standard.set(nodeHostname, forKey: Self.hostnameKey)
        }
    }

    private(set) var backendState: String = "Stopped"
    private(set) var authURL: String?
    private(set) var selfIP: String?
    private(set) var selfRelay: String?
    private(set) var tailnetName: String?
    private(set) var loginName: String?
    private(set) var lastError: String?
    private(set) var peers: [TsnetPeer] = []
    private(set) var isBusy: Bool = false
    private(set) var socksProxyPort: Int = 0

    private var pollTask: Task<Void, Never>?
    private var hasStartedEngine = false

    var isRunning: Bool {
        backendState == "Running" && selfIP != nil
    }

    var needsLogin: Bool {
        backendState == "NeedsLogin"
    }

    var shortStatusLabel: String {
        if !isEnabled {
            return "未开启（走系统网络）"
        }
        switch backendState {
        case "Running":
            if let selfIP {
                if let selfRelay, !selfRelay.isEmpty {
                    return "已连 · \(selfIP) · \(selfRelay)"
                }
                return "已连 · \(selfIP)"
            }
            return "已连接"
        case "NeedsLogin":
            return "待授权登录"
        case "Starting", "NeedsMachineAuth":
            return "接入 Tailnet 中..."
        case "Stopped", "NoState":
            return isBusy ? "启动中..." : "未启动"
        default:
            return backendState
        }
    }

    private init() {
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            self.isEnabled = true
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
        } else {
            self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        self.nodeHostname = UserDefaults.standard.string(forKey: Self.hostnameKey) ?? "iconnector-iphone"
    }

    private func stateDirectoryPath() -> String {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("tsnet-state", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    func startIfEnabled() {
        guard isEnabled else { return }
        if !hasStartedEngine {
            start(authKey: "")
        } else {
            refreshStatusNow()
        }
    }

    func start(authKey: String = "") {
        isBusy = true
        lastError = nil
        let dir = stateDirectoryPath()
        let host = nodeHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "iconnector-iphone"
            : nodeHostname.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached(priority: .userInitiated) {
            let payload = Self.callStart(stateDir: dir, hostname: host, authKey: authKey)
            await MainActor.run {
                self.hasStartedEngine = true
                self.isBusy = false
                self.apply(payload)
                self.startPolling()
            }
        }
    }

    func requestLoginURL() {
        if !hasStartedEngine {
            start(authKey: "")
            return
        }
        isBusy = true
        Task.detached(priority: .userInitiated) {
            let payload = Self.callRequestLoginURL()
            await MainActor.run {
                self.isBusy = false
                self.apply(payload)
            }
        }
    }

    func refreshStatusNow() {
        Task.detached(priority: .utility) {
            let payload = Self.callGetStatus()
            await MainActor.run {
                self.apply(payload)
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        hasStartedEngine = false
        Task.detached(priority: .userInitiated) {
            tsnet_stop()
            await MainActor.run {
                self.backendState = "Stopped"
                self.authURL = nil
                self.selfIP = nil
                self.peers = []
                self.lastError = nil
                self.socksProxyPort = 0
            }
        }
    }

    func logoutAndReset() {
        pollTask?.cancel()
        pollTask = nil
        hasStartedEngine = false
        isBusy = true
        let dir = stateDirectoryPath()
        Task.detached(priority: .userInitiated) {
            _ = Self.callLogout()
            try? FileManager.default.removeItem(atPath: dir)
            await MainActor.run {
                self.isBusy = false
                self.backendState = "Stopped"
                self.authURL = nil
                self.selfIP = nil
                self.tailnetName = nil
                self.loginName = nil
                self.peers = []
                self.lastError = nil
                self.socksProxyPort = 0
            }
        }
    }

    func fetchLogs() async -> String {
        await Task.detached(priority: .utility) {
            guard let ptr = tsnet_get_logs() else { return "" }
            defer { tsnet_free_string(ptr) }
            return String(cString: ptr)
        }.value
    }

    /// 按 IP / 主机名 / MagicDNS 查找对应的 Tailnet 节点（用于展示是否打洞直连）
    func peer(matchingHost host: String) -> TsnetPeer? {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        return peers.first { peer in
            peer.ip.lowercased() == lower
                || peer.hostName.lowercased() == lower
                || peer.dnsName.lowercased() == lower
        }
    }

    func pingPeer(ip: String) async -> TsnetPingResult {
        let result = await Task.detached(priority: .userInitiated) {
            Self.callPingPeer(ip: ip)
        }.value
        refreshStatusNow()
        return result
    }

    func diagnoseURL(_ urlString: String) async -> String {
        await Task.detached(priority: .userInitiated) {
            let cURL = strdup(urlString)
            defer { free(cURL) }
            guard let ptr = tsnet_diagnose_url(cURL) else {
                return "tsnet_diagnose_url returned nil"
            }
            defer { tsnet_free_string(ptr) }
            return String(cString: ptr)
        }.value
    }

    /// 等待内置 Tailscale 就绪并打开一条仅本 App 进程可见的 `127.0.0.1:<port> -> target` 加密转发通道。
    func openForward(host: String, port: Int) async throws -> (id: Int64, localPort: Int) {
        if !hasStartedEngine {
            start(authKey: "")
        }

        // 最多等待 15 秒进入 Running 状态
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if isRunning { break }
            if needsLogin {
                throw EmbeddedTailscaleError.needsLogin
            }
            if let err = lastError, !err.isEmpty, backendState == "Error" {
                throw EmbeddedTailscaleError.startFailed(err)
            }
            let payload = await Task.detached(priority: .userInitiated) {
                Self.callGetStatus()
            }.value
            apply(payload)
            if isRunning { break }
            if needsLogin {
                throw EmbeddedTailscaleError.needsLogin
            }
            try await Task.sleep(for: .milliseconds(350))
        }

        guard isRunning else {
            if needsLogin { throw EmbeddedTailscaleError.needsLogin }
            throw EmbeddedTailscaleError.timeout
        }

        let target = "\(host):\(port)"
        let response = await Task.detached(priority: .userInitiated) {
            Self.callOpenForward(target: target)
        }.value

        if let err = response.error, !err.isEmpty {
            throw EmbeddedTailscaleError.forwardFailed(err)
        }
        guard let id = response.id, let localPort = response.port, localPort > 0 else {
            throw EmbeddedTailscaleError.forwardFailed("未返回有效的本地转发端口")
        }
        return (id, localPort)
    }

    func closeForward(id: Int64) {
        Task.detached(priority: .utility) {
            tsnet_close_forward(id)
        }
    }

    /// 确保本地共享给内置浏览器（WKWebView）的智能分流 SOCKS5 代理已启动并返回端口号。
    func ensureSocksProxyPort() async throws -> Int {
        if isEnabled && !hasStartedEngine {
            start(authKey: "")
        }
        if socksProxyPort > 0 {
            return socksProxyPort
        }
        let response = await Task.detached(priority: .userInitiated) {
            Self.callEnsureSocksProxy()
        }.value
        if let err = response.error, !err.isEmpty {
            throw EmbeddedTailscaleError.forwardFailed(err)
        }
        guard let port = response.port, port > 0 else {
            throw EmbeddedTailscaleError.forwardFailed("未返回有效的本地代理端口")
        }
        self.socksProxyPort = port
        return port
    }

    // MARK: - Polling & State Mapping

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let payload = await Task.detached(priority: .utility) {
                    Self.callGetStatus()
                }.value
                self.apply(payload)
                let delaySeconds: UInt64 = self.isRunning ? 4 : 1
                try? await Task.sleep(for: .seconds(delaySeconds))
            }
        }
    }

    private func apply(_ payload: TsnetStatusPayload) {
        backendState = payload.state
        if let url = payload.authURL, !url.isEmpty {
            authURL = url
        } else if payload.state == "Running" {
            authURL = nil
        }
        selfIP = payload.selfIP
        selfRelay = payload.selfRelay
        tailnetName = payload.tailnetName
        loginName = payload.loginName
        if let err = payload.error, !err.isEmpty {
            lastError = err
        } else if payload.state == "Running" {
            lastError = nil
        }
        if let incomingPeers = payload.peers {
            peers = incomingPeers.sorted { lhs, rhs in
                if lhs.online != rhs.online { return lhs.online && !rhs.online }
                return lhs.hostName.localizedCaseInsensitiveCompare(rhs.hostName) == .orderedAscending
            }
        }
    }

    // MARK: - Nonisolated CGo Helpers

    private nonisolated static func callStart(stateDir: String, hostname: String, authKey: String) -> TsnetStatusPayload {
        let cDir = strdup(stateDir)
        let cHost = strdup(hostname)
        let cKey = strdup(authKey)
        defer {
            free(cDir)
            free(cHost)
            free(cKey)
        }
        guard let ptr = tsnet_start(cDir, cHost, cKey) else {
            return TsnetStatusPayload(state: "Error", authURL: nil, selfIP: nil, selfRelay: nil, hostname: nil, tailnetName: nil, loginName: nil, error: "tsnet_start returned nil", peers: nil)
        }
        defer { tsnet_free_string(ptr) }
        return decodeStatus(String(cString: ptr))
    }

    private nonisolated static func callRequestLoginURL() -> TsnetStatusPayload {
        guard let ptr = tsnet_request_login_url() else {
            return TsnetStatusPayload(state: "Stopped", authURL: nil, selfIP: nil, selfRelay: nil, hostname: nil, tailnetName: nil, loginName: nil, error: nil, peers: nil)
        }
        defer { tsnet_free_string(ptr) }
        return decodeStatus(String(cString: ptr))
    }

    private nonisolated static func callGetStatus() -> TsnetStatusPayload {
        guard let ptr = tsnet_get_status_json() else {
            return TsnetStatusPayload(state: "Stopped", authURL: nil, selfIP: nil, selfRelay: nil, hostname: nil, tailnetName: nil, loginName: nil, error: nil, peers: nil)
        }
        defer { tsnet_free_string(ptr) }
        return decodeStatus(String(cString: ptr))
    }

    private nonisolated static func callLogout() -> TsnetStatusPayload {
        guard let ptr = tsnet_logout() else {
            return TsnetStatusPayload(state: "Stopped", authURL: nil, selfIP: nil, selfRelay: nil, hostname: nil, tailnetName: nil, loginName: nil, error: nil, peers: nil)
        }
        defer { tsnet_free_string(ptr) }
        return decodeStatus(String(cString: ptr))
    }

    private nonisolated static func callPingPeer(ip: String) -> TsnetPingResult {
        let cIP = strdup(ip)
        defer { free(cIP) }
        guard let ptr = tsnet_ping_peer(cIP) else {
            return TsnetPingResult(direct: false, endpoint: nil, derp: nil, latencyMs: nil, error: "tsnet_ping_peer returned nil")
        }
        defer { tsnet_free_string(ptr) }
        let json = String(cString: ptr)
        if let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(TsnetPingResult.self, from: data) {
            return decoded
        }
        return TsnetPingResult(direct: false, endpoint: nil, derp: nil, latencyMs: nil, error: "无法解析 Ping 响应")
    }

    private nonisolated static func callOpenForward(target: String) -> TsnetForwardPayload {
        let cTarget = strdup(target)
        defer { free(cTarget) }
        guard let ptr = tsnet_open_forward(cTarget) else {
            return TsnetForwardPayload(id: nil, port: nil, error: "tsnet_open_forward returned nil")
        }
        defer { tsnet_free_string(ptr) }
        let json = String(cString: ptr)
        if let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(TsnetForwardPayload.self, from: data) {
            return decoded
        }
        return TsnetForwardPayload(id: nil, port: nil, error: "无法解析转发响应")
    }

    private nonisolated static func callEnsureSocksProxy() -> TsnetSocksProxyPayload {
        guard let ptr = tsnet_ensure_socks_proxy() else {
            return TsnetSocksProxyPayload(port: nil, error: "tsnet_ensure_socks_proxy returned nil")
        }
        defer { tsnet_free_string(ptr) }
        let json = String(cString: ptr)
        if let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(TsnetSocksProxyPayload.self, from: data) {
            return decoded
        }
        return TsnetSocksProxyPayload(port: nil, error: "无法解析代理端口响应")
    }

    private nonisolated static func decodeStatus(_ json: String) -> TsnetStatusPayload {
        if let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(TsnetStatusPayload.self, from: data) {
            return decoded
        }
        return TsnetStatusPayload(state: "Error", authURL: nil, selfIP: nil, selfRelay: nil, hostname: nil, tailnetName: nil, loginName: nil, error: "状态 JSON 解析失败", peers: nil)
    }
}
