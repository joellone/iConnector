import SwiftUI
import SwiftData
import WebKit
import Network

enum BrowserProxyMode: String, CaseIterable {
    case httpConnect = "HTTP CONNECT"
    case socks5 = "SOCKS5"
}

@MainActor
@Observable
final class BrowserController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private static let dataStoreUUID = UUID(uuidString: "E6B1F8D0-7C2A-4D88-9F11-8B5D9E1C2A01")!

    var addressInput: String = ""
    private(set) var currentURLString: String = ""
    private(set) var pageTitle: String = ""
    private(set) var isLoading: Bool = false
    private(set) var estimatedProgress: Double = 0
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var lastError: String?
    private(set) var activeProxyPort: Int = 0
    private(set) var proxyMode: BrowserProxyMode = .httpConnect
    private(set) var upstreamStrategy: BrowserUpstreamStrategy = .auto
    var useDesktopMode: Bool = false

    /// 跨 Tab / 从终端打开链接时的全局路由
    var selectedMainTab: RootTab = .hosts

    private(set) var webView: WKWebView?
    private var configuredProxyMode: BrowserProxyMode?
    private var observations: [NSKeyValueObservation] = []
    private weak var boundSessionStore: SessionStore?

    func bindSessionStore(_ store: SessionStore) {
        boundSessionStore = store
        syncRouterConfig()
    }

    func activeJumpSession(in store: SessionStore?) -> TerminalSessionRecord? {
        guard let store else { return nil }
        switch upstreamStrategy {
        case .tsnetOnly:
            return nil
        case .sshSession(let id):
            return store.sessions.first(where: { $0.hostID == id && $0.manager.activeSSHClient != nil })
        case .auto:
            return store.sessions.first(where: { $0.manager.activeSSHClient != nil })
        }
    }

    func syncRouterConfig() {
        let tsPort = EmbeddedTailscaleManager.shared.socksProxyPort
        let strategy = upstreamStrategy
        let store = boundSessionStore
        BrowserProxyRouter.shared.updateRouting(tsnetPort: tsPort, strategy: strategy) { requestedStrategy in
            await MainActor.run {
                guard let store else { return nil }
                switch requestedStrategy {
                case .tsnetOnly:
                    return nil
                case .sshSession(let id):
                    if let rec = store.sessions.first(where: { $0.hostID == id }),
                       let client = rec.manager.activeSSHClient {
                        return (rec.alias, client)
                    }
                    return nil
                case .auto:
                    if let rec = store.sessions.first(where: { $0.manager.activeSSHClient != nil }),
                       let client = rec.manager.activeSSHClient {
                        return (rec.alias, client)
                    }
                    return nil
                }
            }
        }
    }

    func setUpstreamStrategy(_ strategy: BrowserUpstreamStrategy) {
        upstreamStrategy = strategy
        syncRouterConfig()
    }

    var hasActivePage: Bool {
        !currentURLString.isEmpty
    }

    func openInBrowserTab(urlString: String) {
        selectedMainTab = .browser
        navigate(to: urlString)
    }

    func navigate(to rawInput: String) {
        guard let url = Self.normalizeURL(rawInput) else {
            lastError = "网址格式无效：\(rawInput)"
            return
        }
        lastError = nil
        addressInput = url.absoluteString
        currentURLString = url.absoluteString

        Task { @MainActor in
            await ensureWebViewConfigured()
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            webView?.load(request)
        }
    }

    func ensureWebViewConfigured(forceRebuild: Bool = false) async {
        let tsManager = EmbeddedTailscaleManager.shared
        var tsnetPort = 0

        if tsManager.isEnabled {
            do {
                tsnetPort = try await tsManager.ensureSocksProxyPort()
            } catch {
                lastError = error.localizedDescription
            }
        }

        var desiredPort = tsnetPort
        if proxyMode == .httpConnect {
            do {
                desiredPort = try await BrowserProxyRouter.shared.ensureStarted()
            } catch {
                lastError = error.localizedDescription
            }
        }
        syncRouterConfig()

        if !forceRebuild, webView != nil, activeProxyPort == desiredPort, configuredProxyMode == proxyMode {
            return
        }

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        // 使用独立持久化 DataStore（非 .default()），避免默认网络进程缓存旧直连连接池导致 proxyConfigurations 不生效
        let dataStore = WKWebsiteDataStore(forIdentifier: Self.dataStoreUUID)
        if desiredPort > 0, let nwPort = NWEndpoint.Port(rawValue: UInt16(desiredPort)) {
            let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            var proxyConfig: ProxyConfiguration
            switch proxyMode {
            case .httpConnect:
                proxyConfig = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
            case .socks5:
                proxyConfig = ProxyConfiguration(socksv5Proxy: endpoint)
            }
            proxyConfig.allowFailover = false
            dataStore.proxyConfigurations = [proxyConfig]
        } else {
            dataStore.proxyConfigurations = []
        }
        config.websiteDataStore = dataStore

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.backgroundColor = UIColor(hex: 0x0B0E14)
        wv.scrollView.backgroundColor = UIColor(hex: 0x0B0E14)
        applyUserAgent(to: wv)

        observations.removeAll()
        observations = [
            wv.observe(\.isLoading, options: [.new]) { [weak self] w, _ in
                Task { @MainActor in self?.isLoading = w.isLoading }
            },
            wv.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
                Task { @MainActor in self?.estimatedProgress = w.estimatedProgress }
            },
            wv.observe(\.canGoBack, options: [.new]) { [weak self] w, _ in
                Task { @MainActor in self?.canGoBack = w.canGoBack }
            },
            wv.observe(\.canGoForward, options: [.new]) { [weak self] w, _ in
                Task { @MainActor in self?.canGoForward = w.canGoForward }
            },
            wv.observe(\.title, options: [.new]) { [weak self] w, _ in
                Task { @MainActor in self?.pageTitle = w.title ?? "" }
            },
            wv.observe(\.url, options: [.new]) { [weak self] w, _ in
                Task { @MainActor in
                    guard let urlStr = w.url?.absoluteString, !urlStr.isEmpty else { return }
                    self?.currentURLString = urlStr
                    self?.addressInput = urlStr
                }
            }
        ]

        self.webView = wv
        self.activeProxyPort = desiredPort
        self.configuredProxyMode = proxyMode
    }

    func switchProxyMode(to mode: BrowserProxyMode) {
        guard proxyMode != mode else { return }
        proxyMode = mode
        let target = currentURLString
        Task { @MainActor in
            await ensureWebViewConfigured(forceRebuild: true)
            if !target.isEmpty, let url = URL(string: target) {
                lastError = nil
                webView?.load(URLRequest(url: url))
            }
        }
    }

    func toggleDesktopMode() {
        useDesktopMode.toggle()
        if let webView {
            applyUserAgent(to: webView)
            webView.reload()
        }
    }

    private func applyUserAgent(to webView: WKWebView) {
        if useDesktopMode {
            webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        } else {
            webView.customUserAgent = nil
        }
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func reloadOrStop() {
        guard let webView else { return }
        if isLoading {
            webView.stopLoading()
        } else {
            lastError = nil
            webView.reload()
        }
    }

    func goHome() {
        webView?.stopLoading()
        currentURLString = ""
        pageTitle = ""
        addressInput = ""
        lastError = nil
    }

    func clearWebsiteData() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore(forIdentifier: Self.dataStoreUUID).removeData(ofTypes: types, modifiedSince: .distantPast) {}
    }

    static func normalizeURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            return URL(string: trimmed)
        }
        return URL(string: "http://\(trimmed)")
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        lastError = nil
    }

    /// 放行 Tailscale 内网自签名 HTTPS 证书（如 100.x.y.z / *.ts.net / 内网短主机名）
    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            let host = challenge.protectionSpace.host.lowercased()
            let isInternal = host.hasPrefix("100.")
                || host.hasSuffix(".ts.net")
                || !host.contains(".")
                || host.hasPrefix("192.168.")
                || host.hasPrefix("10.")
                || host == "localhost"
                || host == "127.0.0.1"
            if isInternal {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }

    /// 支持 target="_blank" 弹窗链接在当前内置浏览器打开（保持 Tailscale 代理通道）
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    private func handleLoadError(_ error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled { return }
        lastError = "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))"
    }
}

private struct PersistentWebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WebViewMountHost {
        WebViewMountHost(webView: webView)
    }

    func updateUIView(_ uiView: WebViewMountHost, context: Context) {
        uiView.mountIfNeeded(webView)
    }

    static func dismantleUIView(_ uiView: WebViewMountHost, coordinator: ()) {
        uiView.detachWithoutDestroying()
    }
}

@MainActor
private final class WebViewMountHost: UIView {
    private weak var mountedWebView: WKWebView?

    init(webView: WKWebView) {
        super.init(frame: .zero)
        backgroundColor = UIColor(hex: 0x0B0E14)
        mountIfNeeded(webView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func mountIfNeeded(_ webView: WKWebView) {
        if webView.superview !== self {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            webView.frame = bounds
            addSubview(webView)
            mountedWebView = webView
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let wv = mountedWebView, wv.superview === self, wv.frame != bounds {
            wv.frame = bounds
        }
    }

    func detachWithoutDestroying() {
        if let wv = mountedWebView, wv.superview === self {
            wv.removeFromSuperview()
        }
        mountedWebView = nil
    }
}

struct TailscaleBrowserView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var systemOpenURL
    @Environment(BrowserController.self) private var browser
    @Environment(SessionStore.self) private var sessionStore
    @Query(sort: \BrowserBookmark.createdAt, order: .reverse) private var bookmarks: [BrowserBookmark]
    @Query(sort: \ServerHost.lastConnectedAt, order: .reverse) private var hosts: [ServerHost]

    @State private var tsManager = EmbeddedTailscaleManager.shared
    @State private var keepAliveManager = BackgroundKeepAliveManager.shared
    @State private var showingSettings = false
    @State private var showingDiagnostics = false
    @State private var diagnosticReport = ""
    @State private var isDiagnosing = false
    @State private var selectedPeerForPorts: TsnetPeer?
    @State private var customPortText = "3000"
    @FocusState private var isAddressFocused: Bool

    private let commonPorts = [80, 3000, 5173, 8000, 8080, 8888, 9000]

    private var currentBookmark: BrowserBookmark? {
        guard !browser.currentURLString.isEmpty else { return nil }
        return bookmarks.first(where: { $0.urlString == browser.currentURLString })
    }

    var body: some View {
        @Bindable var bindableBrowser = browser

        VStack(spacing: 0) {
            addressBar(addressText: $bindableBrowser.addressInput)

            if browser.isLoading {
                ProgressView(value: max(0.08, browser.estimatedProgress))
                    .progressViewStyle(.linear)
                    .tint(AppTheme.accentGreen)
                    .frame(height: 2)
            }

            if tsManager.isEnabled && tsManager.needsLogin {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(AppTheme.accentBlue)
                    Text("内置 Tailscale 尚未登录，无法访问 100.x 内网网页")
                        .font(.system(size: 12))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    Button("去登录") {
                        showingSettings = true
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.accentBlue, in: Capsule())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(AppTheme.accentBlue.opacity(0.16))
            }

            if let error = browser.lastError, !error.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .foregroundStyle(AppTheme.accentRed)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button("诊断") {
                        runDiagnostics()
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.accentBlue, in: Capsule())

                    Button("重试") {
                        browser.reloadOrStop()
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.accentGreen, in: Capsule())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(AppTheme.accentRed.opacity(0.16))
            }

            ZStack {
                AppTheme.background.ignoresSafeArea()

                if browser.hasActivePage, let wv = browser.webView {
                    PersistentWebViewContainer(webView: wv)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    quickLaunchDashboard
                }
            }

            bottomToolbar
        }
        .background(AppTheme.background.ignoresSafeArea())
        .task {
            tsManager.startIfEnabled()
            browser.bindSessionStore(sessionStore)
            await browser.ensureWebViewConfigured()
        }
        .onChange(of: sessionStore.sessions.count) { _, _ in
            browser.syncRouterConfig()
        }
        .sheet(isPresented: $showingSettings) {
            TailscaleSettingsView(tsManager: tsManager, keepAliveManager: keepAliveManager)
        }
        .sheet(item: $selectedPeerForPorts) { peer in
            peerPortPickerSheet(peer: peer)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $showingDiagnostics) {
            diagnosticsSheet
        }
    }

    private func addressBar(addressText: Binding<String>) -> some View {
        let activeSSH = browser.activeJumpSession(in: sessionStore)
        let connectedSessions = sessionStore.sessions.filter { $0.manager.activeSSHClient != nil }

        return HStack(spacing: 8) {
            Menu {
                Section("内网代理出口") {
                    Button {
                        browser.setUpstreamStrategy(.auto)
                    } label: {
                        if browser.upstreamStrategy == .auto {
                            Label("自动（已连 SSH 跳板优先，否则走 TS）", systemImage: "checkmark")
                        } else {
                            Text("自动（已连 SSH 跳板优先，否则走 TS）")
                        }
                    }

                    ForEach(connectedSessions) { rec in
                        Button {
                            browser.setUpstreamStrategy(.sshSession(rec.hostID))
                        } label: {
                            if browser.upstreamStrategy == .sshSession(rec.hostID) {
                                Label("SSH 跳板：\(rec.alias)", systemImage: "checkmark")
                            } else {
                                Text("SSH 跳板：\(rec.alias)")
                            }
                        }
                    }

                    Button {
                        browser.setUpstreamStrategy(.tsnetOnly)
                    } label: {
                        if browser.upstreamStrategy == .tsnetOnly {
                            Label("仅内置 Tailscale（tsnet）", systemImage: "checkmark")
                        } else {
                            Text("仅内置 Tailscale（tsnet）")
                        }
                    }
                }

                if connectedSessions.isEmpty {
                    Section {
                        Button {
                            browser.selectedMainTab = .hosts
                        } label: {
                            Label("去连接一台 SSH 主机作为跳板…", systemImage: "terminal")
                        }
                    }
                }

                Divider()

                Button {
                    showingSettings = true
                } label: {
                    Label("Tailscale 与后台保活设置…", systemImage: "gearshape")
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(activeSSH != nil ? AppTheme.accentGreen : proxyBadgeColor)
                        .frame(width: 7, height: 7)
                    Text(activeSSH != nil ? "SSH·\(activeSSH!.alias)" : "TS")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(activeSSH != nil ? AppTheme.accentGreen : proxyBadgeColor)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background((activeSSH != nil ? AppTheme.accentGreen : proxyBadgeColor).opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                Image(systemName: browser.hasActivePage ? "globe" : "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(AppTheme.textSecondary)

                TextField("输入 Tailscale 地址（如 100.x.y.z:3000）", text: addressText)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(AppTheme.textPrimary)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($isAddressFocused)
                    .onSubmit {
                        isAddressFocused = false
                        browser.navigate(to: browser.addressInput)
                    }

                if !browser.addressInput.isEmpty && isAddressFocused {
                    Button {
                        browser.addressInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isAddressFocused ? AppTheme.accentGreen.opacity(0.6) : AppTheme.border, lineWidth: 1)
            )

            if isAddressFocused {
                Button("前往") {
                    isAddressFocused = false
                    browser.navigate(to: browser.addressInput)
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppTheme.accentGreen)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AppTheme.surface)
        .overlay(alignment: .bottom) {
            Divider().overlay(AppTheme.border)
        }
    }

    private var quickLaunchDashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 顶部说明卡片
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(AppTheme.accentBlue.opacity(0.16))
                            .frame(width: 44, height: 44)
                        Image(systemName: "safari.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(AppTheme.accentBlue)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Tailscale / SSH 共享浏览器")
                            .font(.headline)
                            .foregroundStyle(AppTheme.textPrimary)
                        if let jump = browser.activeJumpSession(in: sessionStore) {
                            Text("已自动复用 SSH 跳板「\(jump.alias)」访问内网子网（:\(browser.activeProxyPort)），兼容 Shadowrocket")
                                .font(.caption)
                                .foregroundStyle(AppTheme.accentGreen)
                        } else {
                            Text(browser.activeProxyPort > 0
                                 ? "共享内置 tsnet 通道（\(browser.proxyMode.rawValue) :\(browser.activeProxyPort)）；连上任意 SSH 主机后还可自动走 SSH 跳板"
                                 : "等待内置 Tailscale 代理就绪…")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    Spacer()
                }
                .padding(14)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(AppTheme.border, lineWidth: 1)
                )

                // 书签收藏
                if !bookmarks.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("常用书签")
                            .font(.subheadline.bold())
                            .foregroundStyle(AppTheme.textSecondary)

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            ForEach(bookmarks) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(AppTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(item.urlString.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: ""))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(AppTheme.textSecondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(AppTheme.border, lineWidth: 1)
                                )
                                .onTapGesture {
                                    browser.navigate(to: item.urlString)
                                }
                                .contextMenu {
                                    Button(role: .destructive) {
                                        modelContext.delete(item)
                                        try? modelContext.save()
                                    } label: {
                                        Label("删除书签", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }

                // Tailnet 在线服务器快捷入口
                let serverPeers = tsManager.peers.filter {
                    let os = $0.os.lowercased()
                    return os == "linux" || os == "macos" || os == "windows"
                }

                if !serverPeers.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Tailnet 服务器快捷访问（点选端口打开 Web）")
                            .font(.subheadline.bold())
                            .foregroundStyle(AppTheme.textSecondary)

                        ForEach(serverPeers) { peer in
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(peer.online ? AppTheme.accentGreen : AppTheme.textMuted)
                                    .frame(width: 9, height: 9)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.hostName)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(AppTheme.textPrimary)
                                    Text("\(peer.ip) · \(peer.os)")
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(AppTheme.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 15))
                                    .foregroundStyle(AppTheme.accentGreen)
                            }
                            .padding(13)
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(AppTheme.border, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedPeerForPorts = peer
                            }
                        }
                    }
                } else if !hosts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("已保存主机")
                            .font(.subheadline.bold())
                            .foregroundStyle(AppTheme.textSecondary)

                        ForEach(hosts) { host in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.alias)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(AppTheme.textPrimary)
                                    Text(host.hostname)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(AppTheme.textSecondary)
                                }
                                Spacer()
                                Button("打开 :3000") {
                                    browser.navigate(to: "http://\(host.hostname):3000")
                                }
                                .font(.caption.bold())
                                .foregroundStyle(.black)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(AppTheme.accentGreen, in: Capsule())
                            }
                            .padding(13)
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func peerPortPickerSheet(peer: TsnetPeer) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(peer.hostName) (\(peer.ip))")
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(AppTheme.textSecondary)

                Text("选择常用端口一键打开")
                    .font(.subheadline.bold())
                    .foregroundStyle(AppTheme.textPrimary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84))], spacing: 10) {
                    ForEach(commonPorts, id: \.self) { port in
                        Button {
                            selectedPeerForPorts = nil
                            let url = port == 80 ? "http://\(peer.ip)" : "http://\(peer.ip):\(port)"
                            browser.navigate(to: url)
                        } label: {
                            Text(":\(port)")
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(AppTheme.accentGreen)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider().overlay(AppTheme.border)

                HStack(spacing: 10) {
                    TextField("自定义端口，如 7860", text: $customPortText)
                        .keyboardType(.numberPad)
                        .font(.system(size: 15, design: .monospaced))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button("HTTP") {
                        let p = customPortText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !p.isEmpty else { return }
                        selectedPeerForPorts = nil
                        browser.navigate(to: "http://\(peer.ip):\(p)")
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(AppTheme.accentGreen, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button("HTTPS") {
                        let p = customPortText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !p.isEmpty else { return }
                        selectedPeerForPorts = nil
                        browser.navigate(to: "https://\(peer.ip):\(p)")
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(AppTheme.accentBlue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                Spacer()
            }
            .padding(20)
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("打开内网 Web 服务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { selectedPeerForPorts = nil }
                }
            }
        }
    }

    private var bottomToolbar: some View {
        HStack {
            Button { browser.goBack() } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .disabled(!browser.canGoBack)
            .foregroundStyle(browser.canGoBack ? AppTheme.textPrimary : AppTheme.textMuted)

            Button { browser.goForward() } label: {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .disabled(!browser.canGoForward)
            .foregroundStyle(browser.canGoForward ? AppTheme.textPrimary : AppTheme.textMuted)

            Button { browser.reloadOrStop() } label: {
                Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .disabled(!browser.hasActivePage)
            .foregroundStyle(browser.hasActivePage ? AppTheme.textPrimary : AppTheme.textMuted)

            Button { browser.goHome() } label: {
                Image(systemName: "house")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .foregroundStyle(AppTheme.textPrimary)

            Button { toggleBookmark() } label: {
                Image(systemName: currentBookmark != nil ? "star.fill" : "star")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .disabled(!browser.hasActivePage)
            .foregroundStyle(currentBookmark != nil ? AppTheme.accentAmber : (browser.hasActivePage ? AppTheme.textPrimary : AppTheme.textMuted))

            Menu {
                Button {
                    browser.toggleDesktopMode()
                } label: {
                    Label(browser.useDesktopMode ? "切换回移动版网页" : "请求桌面版网页", systemImage: browser.useDesktopMode ? "iphone" : "desktopcomputer")
                }

                if !browser.currentURLString.isEmpty {
                    Button {
                        UIPasteboard.general.string = browser.currentURLString
                    } label: {
                        Label("复制当前网址", systemImage: "doc.on.doc")
                    }

                    if let url = URL(string: browser.currentURLString) {
                        Button {
                            systemOpenURL(url)
                        } label: {
                            Label("在系统 Safari 中打开", systemImage: "safari")
                        }
                    }
                }

                Divider()

                Menu("代理模式（当前：\(browser.proxyMode.rawValue)）") {
                    ForEach(BrowserProxyMode.allCases, id: \.self) { mode in
                        Button {
                            browser.switchProxyMode(to: mode)
                        } label: {
                            if browser.proxyMode == mode {
                                Label(mode.rawValue, systemImage: "checkmark")
                            } else {
                                Text(mode.rawValue)
                            }
                        }
                    }
                }

                Button {
                    runDiagnostics()
                } label: {
                    Label("通道连通性诊断", systemImage: "stethoscope")
                }

                Divider()

                Button(role: .destructive) {
                    browser.clearWebsiteData()
                } label: {
                    Label("清除浏览器缓存与 Cookie", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(AppTheme.textPrimary)
            }
        }
        .padding(.vertical, 10)
        .background(AppTheme.surface)
        .overlay(alignment: .top) {
            Divider().overlay(AppTheme.border)
        }
    }

    private var proxyBadgeColor: Color {
        if !tsManager.isEnabled { return AppTheme.textMuted }
        if tsManager.isRunning && browser.activeProxyPort > 0 { return AppTheme.accentGreen }
        if tsManager.needsLogin { return AppTheme.accentBlue }
        return AppTheme.accentAmber
    }

    private func toggleBookmark() {
        guard !browser.currentURLString.isEmpty else { return }
        if let existing = currentBookmark {
            modelContext.delete(existing)
        } else {
            let title = browser.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackTitle = URL(string: browser.currentURLString)?.host ?? browser.currentURLString
            let bm = BrowserBookmark(
                title: title.isEmpty ? fallbackTitle : title,
                urlString: browser.currentURLString
            )
            modelContext.insert(bm)
        }
        try? modelContext.save()
    }

    private func runDiagnostics() {
        showingDiagnostics = true
        isDiagnosing = true
        browser.syncRouterConfig()
        let targetURL = browser.currentURLString.isEmpty ? browser.addressInput : browser.currentURLString
        let proxyModeLabel = browser.proxyMode.rawValue
        let lastErr = browser.lastError ?? "(none)"
        let routerStats = BrowserProxyRouter.shared.snapshotStats()

        Task {
            var sshProbeLine = "SSH 跳板：未指定目标地址"
            if let url = BrowserController.normalizeURL(targetURL), let host = url.host {
                let port = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
                sshProbeLine = await BrowserProxyRouter.shared.probeViaSSH(host: host, port: port)
            }
            let goReport = await tsManager.diagnoseURL(targetURL)
            let logs = await tsManager.fetchLogs()
            let recentLogs = logs.split(separator: "\n").suffix(12).joined(separator: "\n")
            diagnosticReport = """
            WebView ProxyMode: \(proxyModeLabel) (port=\(browser.activeProxyPort))
            WebView LastError: \(lastErr)
            RouterPort: \(routerStats.port) | RouterHits: \(routerStats.hitCount)
            RouterLast: \(routerStats.lastTarget) -> \(routerStats.lastRoute) \(routerStats.lastError)
            \(sshProbeLine)
            --- tsnet 探测 ---
            \(goReport)
            --- 最近日志 ---
            \(recentLogs)
            """
            isDiagnosing = false
        }
    }

    private var diagnosticsSheet: some View {
        NavigationStack {
            ScrollView {
                if isDiagnosing {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(AppTheme.accentGreen)
                        Text("正在通过 tsnet 探测子网路由与目标连通性…")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                } else {
                    Text(diagnosticReport)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(AppTheme.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("通道连通性诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showingDiagnostics = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("复制") {
                        UIPasteboard.general.string = diagnosticReport
                    }
                    .disabled(isDiagnosing || diagnosticReport.isEmpty)
                }
            }
        }
    }
}
