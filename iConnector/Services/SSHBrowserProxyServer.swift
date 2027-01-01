import Foundation
import Citadel
import NIO
import NIOCore
import NIOSSH
import NIOTransportServices

enum BrowserUpstreamStrategy: Equatable, Sendable {
    /// 自动模式：内网/私网/Tailnet 地址优先走已连接的 SSH 会话（direct-tcpip），否则回退内置 Tailscale（tsnet）
    case auto
    /// 强制经由指定已连接的 SSH 会话转发所有请求（类似 ssh -D）
    case sshSession(UUID)
    /// 仅走内置 Tailscale（tsnet）本地代理
    case tsnetOnly
}

struct BrowserProxyRouterStats: Sendable {
    let port: Int
    let hitCount: Int
    let lastTarget: String
    let lastRoute: String
    let lastError: String
}

/// 统一本地代理路由器（127.0.0.1:<port>），支持 HTTP CONNECT 与明文 HTTP 代理：
/// - 在不重建 WKWebView 的前提下，动态把内网请求经由已连接的 SSH 会话（RFC 4254 direct-tcpip）
///   或内置 Tailscale（tsnet）本地代理转发出去。
final class BrowserProxyRouter: @unchecked Sendable {
    static let shared = BrowserProxyRouter()

    private let group = NIOTSEventLoopGroup(loopCount: 2)
    private let lock = NSLock()

    private var serverChannel: Channel?
    private var listenPort: Int = 0
    private var tsnetPort: Int = 0
    private var strategy: BrowserUpstreamStrategy = .auto
    private var sshClientResolver: (@Sendable (BrowserUpstreamStrategy) async -> (alias: String, client: SSHClient)?)?

    private var hitCount: Int = 0
    private var lastTarget: String = ""
    private var lastRoute: String = ""
    private var lastError: String = ""

    private init() {}

    func updateRouting(
        tsnetPort: Int,
        strategy: BrowserUpstreamStrategy,
        sshClientResolver: @escaping @Sendable (BrowserUpstreamStrategy) async -> (alias: String, client: SSHClient)?
    ) {
        lock.lock()
        self.tsnetPort = tsnetPort
        self.strategy = strategy
        self.sshClientResolver = sshClientResolver
        lock.unlock()
    }

    func snapshotStats() -> BrowserProxyRouterStats {
        lock.lock()
        defer { lock.unlock() }
        return BrowserProxyRouterStats(
            port: listenPort,
            hitCount: hitCount,
            lastTarget: lastTarget,
            lastRoute: lastRoute,
            lastError: lastError
        )
    }

    fileprivate func recordHit(target: String, route: String, error: String = "") {
        lock.lock()
        hitCount += 1
        lastTarget = target
        lastRoute = route
        lastError = error
        lock.unlock()
    }

    fileprivate func currentRoutingConfig() -> (
        tsnetPort: Int,
        strategy: BrowserUpstreamStrategy,
        resolver: (@Sendable (BrowserUpstreamStrategy) async -> (alias: String, client: SSHClient)?)?
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (tsnetPort, strategy, sshClientResolver)
    }

    private func currentListenPort() -> Int? {
        lock.withLock {
            serverChannel != nil && listenPort > 0 ? listenPort : nil
        }
    }

    private func installServerChannelIfNeeded(_ channel: Channel, port: Int) -> (port: Int, adopted: Bool) {
        lock.withLock {
            if serverChannel != nil && listenPort > 0 {
                return (listenPort, false)
            }
            self.serverChannel = channel
            self.listenPort = port
            return (port, true)
        }
    }

    func ensureStarted() async throws -> Int {
        if let port = currentListenPort() {
            return port
        }

        let bootstrap = NIOTSListenerBootstrap(group: group)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(BrowserProxyClientHandler(router: self, group: self.group))
            }

        let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        guard let port = channel.localAddress?.port, port > 0 else {
            try? await channel.close().get()
            throw NSError(
                domain: "iConnector.BrowserProxyRouter",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无法获取本地代理监听端口"]
            )
        }

        let result = installServerChannelIfNeeded(channel, port: port)
        if !result.adopted {
            try? await channel.close().get()
        }
        return result.port
    }

    /// 实时探测：验证通过当前已连接的 SSH 会话 `direct-tcpip` 能否连上目标 host:port
    func probeViaSSH(host: String, port: Int) async -> String {
        let cfg = currentRoutingConfig()
        guard let resolver = cfg.resolver,
              let resolved = await resolver(cfg.strategy == .tsnetOnly ? .auto : cfg.strategy) else {
            return "SSH 跳板：当前无已连接的 SSH 会话"
        }

        let start = Date()
        do {
            let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
            let settings = SSHChannelType.DirectTCPIP(
                targetHost: host,
                targetPort: port,
                originatorAddress: originator
            )
            let ch = try await resolved.client.createDirectTCPIPChannel(using: settings) { _ in
                resolved.client.eventLoop.makeSucceededVoidFuture()
            }
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            try? await ch.close().get()
            return "SSH 跳板（\(resolved.alias)）direct-tcpip \(host):\(port): OK (\(ms)ms)"
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return "SSH 跳板（\(resolved.alias)）direct-tcpip \(host):\(port): FAIL (\(ms)ms) \(error.localizedDescription)"
        }
    }

    static func shouldUseSSHTunnel(host: String, strategy: BrowserUpstreamStrategy) -> Bool {
        switch strategy {
        case .tsnetOnly:
            return false
        case .sshSession:
            return true
        case .auto:
            let lower = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if lower.isEmpty { return false }
            if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" {
                return true
            }
            if lower.hasSuffix(".ts.net") || lower.hasSuffix(".local") || lower.hasSuffix(".internal") || (!lower.contains(".") && !lower.contains(":")) {
                return true
            }
            if lower.hasPrefix("100.") || lower.hasPrefix("192.168.") || lower.hasPrefix("10.") || lower.hasPrefix("fd7a:115c:a1e0:") {
                return true
            }
            if lower.hasPrefix("172.") {
                let parts = lower.split(separator: ".")
                if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                    return true
                }
            }
            return false
        }
    }
}

/// 将上游（SSH direct-tcpip 或本地 tsnet 代理）的数据单向回传到 WKWebView 本地连接。
private final class UpstreamToLocalRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let localChannel: Channel

    init(localChannel: Channel) {
        self.localChannel = localChannel
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        localChannel.writeAndFlush(buffer, promise: nil)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            localChannel.close(mode: .output, promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        localChannel.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
        localChannel.close(promise: nil)
    }
}

/// 接收来自 WKWebView 的 HTTP CONNECT（或明文 HTTP 代理）请求并建立双向转发通道。
private final class BrowserProxyClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum State {
        case readingHeader
        case connecting
        case relaying(Channel)
        case closed
    }

    private let router: BrowserProxyRouter
    private let group: EventLoopGroup
    private var state: State = .readingHeader
    private var headerBuffer = ByteBufferAllocator().buffer(capacity: 1024)

    init(router: BrowserProxyRouter, group: EventLoopGroup) {
        self.router = router
        self.group = group
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)

        switch state {
        case .readingHeader:
            headerBuffer.writeBuffer(&incoming)
            guard let headerEndIndex = findHeaderEnd(in: headerBuffer) else {
                if headerBuffer.readableBytes > 32 * 1024 {
                    sendSimpleResponseAndClose(context: context, status: "431 Request Header Fields Too Large")
                }
                return
            }

            let rawRequestSnapshot = headerBuffer
            let headerLength = headerEndIndex - headerBuffer.readerIndex
            guard let headerString = headerBuffer.readString(length: headerLength) else {
                sendSimpleResponseAndClose(context: context, status: "400 Bad Request")
                return
            }
            let trailingBytes = headerBuffer.readableBytes > 0 ? headerBuffer : nil

            guard let parsed = parseHTTPProxyHeader(headerString) else {
                sendSimpleResponseAndClose(context: context, status: "400 Bad Request")
                return
            }

            state = .connecting
            let localChannel = context.channel
            _ = localChannel.setOption(ChannelOptions.autoRead, value: false)

            Task {
                await self.connectUpstream(
                    localChannel: localChannel,
                    parsed: parsed,
                    rawRequest: rawRequestSnapshot,
                    trailingBytes: trailingBytes
                )
            }

        case .connecting:
            // autoRead 已暂停，极少情况下保留到 headerBuffer 等待连接就绪
            headerBuffer.writeBuffer(&incoming)

        case .relaying(let upstream):
            upstream.writeAndFlush(incoming, promise: nil)

        case .closed:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            if case .relaying(let upstream) = state {
                upstream.close(mode: .output, promise: nil)
            }
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if case .relaying(let upstream) = state {
            upstream.close(promise: nil)
        }
        state = .closed
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if case .relaying(let upstream) = state {
            upstream.close(promise: nil)
        }
        state = .closed
        context.close(promise: nil)
    }

    private struct ParsedProxyRequest: Sendable {
        let isConnect: Bool
        let host: String
        let port: Int
        let rewrittenPlainHTTPRequest: String?
    }

    private func connectUpstream(
        localChannel: Channel,
        parsed: ParsedProxyRequest,
        rawRequest: ByteBuffer,
        trailingBytes: ByteBuffer?
    ) async {
        let cfg = router.currentRoutingConfig()
        let targetDesc = "\(parsed.host):\(parsed.port)"
        let wantsSSH = BrowserProxyRouter.shouldUseSSHTunnel(host: parsed.host, strategy: cfg.strategy)

        var sshFailureReason: String?

        // 1. 优先尝试经由已连接的 SSH 会话（direct-tcpip）转发
        if wantsSSH, let resolver = cfg.resolver, let resolved = await resolver(cfg.strategy) {
            do {
                let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                let settings = SSHChannelType.DirectTCPIP(
                    targetHost: parsed.host,
                    targetPort: parsed.port,
                    originatorAddress: originator
                )
                let sshChannel = try await resolved.client.createDirectTCPIPChannel(using: settings) { ch in
                    ch.pipeline.addHandler(UpstreamToLocalRelayHandler(localChannel: localChannel))
                }

                router.recordHit(target: targetDesc, route: "SSH(\(resolved.alias))")

                localChannel.eventLoop.execute {
                    guard case .connecting = self.state else {
                        sshChannel.close(promise: nil)
                        return
                    }
                    self.state = .relaying(sshChannel)

                    if parsed.isConnect {
                        var okBuf = localChannel.allocator.buffer(capacity: 48)
                        okBuf.writeString("HTTP/1.1 200 Connection Established\r\n\r\n")
                        localChannel.writeAndFlush(okBuf, promise: nil)
                        if let trailingBytes, trailingBytes.readableBytes > 0 {
                            sshChannel.writeAndFlush(trailingBytes, promise: nil)
                        }
                    } else if let rewritten = parsed.rewrittenPlainHTTPRequest {
                        var reqBuf = sshChannel.allocator.buffer(capacity: rewritten.utf8.count)
                        reqBuf.writeString(rewritten)
                        if let trailingBytes, trailingBytes.readableBytes > 0 {
                            var copy = trailingBytes
                            reqBuf.writeBuffer(&copy)
                        }
                        sshChannel.writeAndFlush(reqBuf, promise: nil)
                    }

                    if self.headerBuffer.readableBytes > 0 {
                        let extra = self.headerBuffer
                        self.headerBuffer.clear()
                        sshChannel.writeAndFlush(extra, promise: nil)
                    }

                    _ = localChannel.setOption(ChannelOptions.autoRead, value: true)
                    localChannel.read()
                }
                return
            } catch {
                sshFailureReason = "SSH(\(resolved.alias)) failed: \(error.localizedDescription)"
                if case .sshSession = cfg.strategy {
                    router.recordHit(target: targetDesc, route: "SSH(\(resolved.alias))", error: sshFailureReason ?? "")
                    failLocalChannel(localChannel, status: "502 Bad Gateway")
                    return
                }
            }
        } else if case .sshSession = cfg.strategy {
            router.recordHit(target: targetDesc, route: "SSH(disconnected)", error: "选定的 SSH 会话未连接")
            failLocalChannel(localChannel, status: "502 Bad Gateway")
            return
        }

        // 2. 回退或直连到本地 tsnet 双协议代理（127.0.0.1:<tsnetPort>）
        let fallbackPort = cfg.tsnetPort
        guard fallbackPort > 0 else {
            router.recordHit(target: targetDesc, route: "none", error: sshFailureReason ?? "tsnet 本地代理未启动")
            failLocalChannel(localChannel, status: "502 Bad Gateway")
            return
        }

        do {
            let tsnetChannel = try await NIOTSConnectionBootstrap(group: group)
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .channelInitializer { ch in
                    ch.pipeline.addHandler(UpstreamToLocalRelayHandler(localChannel: localChannel))
                }
                .connect(host: "127.0.0.1", port: fallbackPort)
                .get()

            let routeLabel = sshFailureReason == nil ? "tsnet(:\(fallbackPort))" : "tsnet(fallback after SSH fail)"
            router.recordHit(target: targetDesc, route: routeLabel, error: sshFailureReason ?? "")

            localChannel.eventLoop.execute {
                guard case .connecting = self.state else {
                    tsnetChannel.close(promise: nil)
                    return
                }
                self.state = .relaying(tsnetChannel)

                var firstPayload = rawRequest
                if self.headerBuffer.readableBytes > 0 {
                    var extra = self.headerBuffer
                    self.headerBuffer.clear()
                    firstPayload.writeBuffer(&extra)
                }
                tsnetChannel.writeAndFlush(firstPayload, promise: nil)

                _ = localChannel.setOption(ChannelOptions.autoRead, value: true)
                localChannel.read()
            }
        } catch {
            router.recordHit(target: targetDesc, route: "tsnet(err)", error: error.localizedDescription)
            failLocalChannel(localChannel, status: "502 Bad Gateway")
        }
    }

    private func failLocalChannel(_ localChannel: Channel, status: String) {
        localChannel.eventLoop.execute {
            self.state = .closed
            var buf = localChannel.allocator.buffer(capacity: 96)
            buf.writeString("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            localChannel.writeAndFlush(buf).whenComplete { _ in
                localChannel.close(promise: nil)
            }
        }
    }

    private func sendSimpleResponseAndClose(context: ChannelHandlerContext, status: String) {
        state = .closed
        var buf = context.channel.allocator.buffer(capacity: 96)
        buf.writeString("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        context.writeAndFlush(wrapOutboundOut(buf)).whenComplete { _ in
            context.close(promise: nil)
        }
    }

    private func findHeaderEnd(in buffer: ByteBuffer) -> Int? {
        guard let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes),
              bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) {
            if bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
                return buffer.readerIndex + i + 4
            }
        }
        return nil
    }

    private func parseHTTPProxyHeader(_ raw: String) -> ParsedProxyRequest? {
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

        if method == "CONNECT" {
            guard let (host, port) = splitHostPort(target, defaultPort: 443) else { return nil }
            return ParsedProxyRequest(isConnect: true, host: host, port: port, rewrittenPlainHTTPRequest: nil)
        }

        // Plain HTTP proxy request (e.g. GET http://192.168.1.10/path HTTP/1.1)
        var hostHeaderValue: String?
        var filteredHeaders: [String] = []
        for line in lines.dropFirst() where !line.isEmpty {
            let lower = line.lowercased()
            if lower.hasPrefix("proxy-connection:") || lower.hasPrefix("proxy-authorization:") {
                continue
            }
            if lower.hasPrefix("host:") {
                hostHeaderValue = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            }
            filteredHeaders.append(line)
        }

        var targetHostPort = hostHeaderValue ?? ""
        var requestPath = target
        var defaultPort = 80

        if let url = URL(string: target), let scheme = url.scheme, let uHost = url.host {
            defaultPort = scheme.lowercased() == "https" ? 443 : 80
            targetHostPort = url.port != nil ? "\(uHost):\(url.port!)" : uHost
            var path = url.path.isEmpty ? "/" : url.path
            if let q = url.query { path += "?\(q)" }
            requestPath = path
        }

        guard let (host, port) = splitHostPort(targetHostPort, defaultPort: defaultPort) else {
            return nil
        }

        let rewritten = "\(method) \(requestPath) \(version)\r\n" + filteredHeaders.joined(separator: "\r\n") + "\r\n\r\n"
        return ParsedProxyRequest(isConnect: false, host: host, port: port, rewrittenPlainHTTPRequest: rewritten)
    }

    private func splitHostPort(_ raw: String, defaultPort: Int) -> (String, Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // IPv6 literal: [::1]:8080
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()), (1...65535).contains(p) {
                return (host, p)
            }
            return (host, defaultPort)
        }

        if let colonIdx = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colonIdx])
            let portStr = String(trimmed[trimmed.index(after: colonIdx)...])
            if let p = Int(portStr), (1...65535).contains(p), !host.isEmpty {
                return (host, p)
            }
        }
        return (trimmed, defaultPort)
    }
}
