import SwiftUI
import UIKit

enum VNCInteractionMode: String, CaseIterable {
    case trackpad = "触控板"
    case direct = "直点"
}

struct VNCSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var session: VNCSessionRecord
    let onClosePermanently: () -> Void

    @State private var interactionMode: VNCInteractionMode = .trackpad
    @State private var isKeyboardVisible = false
    @State private var isFullscreen = false
    @State private var fitToScreenTrigger = 0
    @State private var zoomOneToOneTrigger = 0

    @State private var ctrlActive = false
    @State private var altActive = false
    @State private var superActive = false
    @State private var clipboardToast: String?
    @State private var tsManager = EmbeddedTailscaleManager.shared

    private var matchedTsPeer: TsnetPeer? {
        guard tsManager.isEnabled, !session.manager.tunnelPeerHost.isEmpty else { return nil }
        return tsManager.peer(matchingHost: session.manager.tunnelPeerHost)
    }

    private var activeModifiers: [UInt32] {
        var mods: [UInt32] = []
        if ctrlActive { mods.append(X11KeySym.controlL) }
        if altActive { mods.append(X11KeySym.altL) }
        if superActive { mods.append(X11KeySym.superL) }
        return mods
    }

    private func consumeModifiersAfterKey() {
        ctrlActive = false
        altActive = false
        superActive = false
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                if !isFullscreen {
                    topBar
                }

                ZStack {
                    if session.manager.currentImage != nil {
                        VNCCanvasRepresentable(
                            manager: session.manager,
                            interactionMode: interactionMode,
                            isKeyboardActive: $isKeyboardVisible,
                            fitToScreenTrigger: fitToScreenTrigger,
                            zoomOneToOneTrigger: zoomOneToOneTrigger,
                            onSendText: { text in
                                session.manager.sendText(text, modifiers: activeModifiers)
                                consumeModifiersAfterKey()
                            },
                            onSendSpecialKey: { sym in
                                session.manager.sendKeyPress(sym, modifiers: activeModifiers)
                                consumeModifiersAfterKey()
                            }
                        )
                        .ignoresSafeArea(edges: isFullscreen ? .all : [])
                    } else {
                        connectionPlaceholder
                    }

                    if isFullscreen {
                        VStack {
                            HStack {
                                Spacer()
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        isFullscreen = false
                                    }
                                } label: {
                                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(9)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                .padding(.top, 10)
                                .padding(.trailing, 14)
                            }
                            Spacer()
                        }
                    }

                    if let toast = clipboardToast {
                        VStack {
                            Spacer()
                            Text(toast)
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.82), in: Capsule())
                                .padding(.bottom, 16)
                        }
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !isFullscreen {
                    bottomControlBar
                }
            }
        }
        .statusBarHidden(isFullscreen)
        .onChange(of: session.manager.remoteClipboard) { _, newValue in
            guard !newValue.isEmpty else { return }
            UIPasteboard.general.string = newValue
            showToast("已同步远程剪贴板到手机")
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                isKeyboardVisible = false
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(AppTheme.surfaceElevated, in: Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(session.manager.desktopName.isEmpty ? session.name : session.manager.desktopName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    if let peer = matchedTsPeer, (peer.isDirectP2P || peer.isActiveTraffic || session.manager.state.isConnected) {
                        BadgePill(
                            peer.compactTunnelBadge,
                            icon: peer.isDirectP2P ? "bolt.fill" : "arrow.triangle.branch",
                            tint: peer.isDirectP2P ? AppTheme.accentGreen : AppTheme.accentAmber
                        )
                    }
                }

                HStack(spacing: 6) {
                    if !session.manager.tunnelLabel.isEmpty {
                        Text(session.manager.tunnelLabel)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(AppTheme.accentGreen)
                            .lineLimit(1)
                    }
                    if session.manager.framebufferWidth > 0 {
                        Text("\(session.manager.framebufferWidth)×\(session.manager.framebufferHeight)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }

            Spacer()

            Menu {
                Button {
                    fitToScreenTrigger += 1
                } label: {
                    Label("适应屏幕缩放", systemImage: "aspectratio")
                }

                Button {
                    zoomOneToOneTrigger += 1
                } label: {
                    Label("1:1 原始像素", systemImage: "1.square")
                }

                Button {
                    session.manager.requestFullRefresh()
                } label: {
                    Label("强制刷新画面", systemImage: "arrow.clockwise")
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isFullscreen = true
                    }
                } label: {
                    Label("全屏沉浸显示", systemImage: "arrow.up.left.and.arrow.down.right")
                }

                Divider()

                Button {
                    session.manager.viewOnly.toggle()
                } label: {
                    Label(session.manager.viewOnly ? "关闭仅观看模式" : "开启仅观看（防误触）", systemImage: session.manager.viewOnly ? "hand.tap" : "eye")
                }

                Button {
                    session.manager.reconnect()
                } label: {
                    Label("重新连接", systemImage: "bolt.horizontal")
                }

                Divider()

                Button(role: .destructive) {
                    isKeyboardVisible = false
                    onClosePermanently()
                    dismiss()
                } label: {
                    Label("断开并关闭会话", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(AppTheme.textSecondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AppTheme.surface)
        .overlay(alignment: .bottom) {
            Divider().overlay(AppTheme.border)
        }
    }

    private var connectionPlaceholder: some View {
        VStack(spacing: 16) {
            switch session.manager.state {
            case .idle:
                ProgressView()
                    .scaleEffect(1.2)
                    .tint(AppTheme.accentGreen)
                Text("正在初始化 VNC 会话...")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .multilineTextAlignment(.center)

            case .connecting(let step):
                ProgressView()
                    .scaleEffect(1.2)
                    .tint(AppTheme.accentGreen)
                Text(step)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .multilineTextAlignment(.center)
                if !session.manager.tunnelLabel.isEmpty {
                    Text(session.manager.tunnelLabel)
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.accentGreen)
                }

            case .connected:
                ProgressView()
                    .tint(AppTheme.accentGreen)
                Text("握手成功，等待首帧画面...")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textSecondary)

            case .failed(let msg), .disconnected(let msg?):
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .font(.system(size: 40))
                    .foregroundStyle(AppTheme.accentRed)
                Text(msg)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                HStack(spacing: 12) {
                    Button("重试连接") {
                        session.manager.reconnect()
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(AppTheme.accentGreen, in: Capsule())

                    Button("返回") {
                        dismiss()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(AppTheme.surfaceElevated, in: Capsule())
                }

            case .disconnected(nil):
                Image(systemName: "display")
                    .font(.system(size: 38))
                    .foregroundStyle(AppTheme.textMuted)
                Text("VNC 会话已断开")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textSecondary)
                Button("重新连接") {
                    session.manager.reconnect()
                }
                .font(.subheadline.bold())
                .foregroundStyle(.black)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(AppTheme.accentGreen, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.background)
    }

    private var bottomControlBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 触控板 / 直点模式切换
                Button {
                    interactionMode = interactionMode == .trackpad ? .direct : .trackpad
                    showToast(interactionMode == .trackpad ? "触控板模式：单指滑鼠标、轻点左键、双指轻点右键" : "直点模式：点哪按哪、长按右键")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: interactionMode == .trackpad ? "computermouse.fill" : "hand.point.up.left.fill")
                            .font(.system(size: 12))
                        Text(interactionMode.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(AppTheme.accentGreen)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(AppTheme.accentGreen.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                // 系统键盘
                Button {
                    isKeyboardVisible.toggle()
                } label: {
                    Image(systemName: isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isKeyboardVisible ? .black : AppTheme.textPrimary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(isKeyboardVisible ? AppTheme.accentGreen : AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                // 快捷鼠标右键 & 滚轮
                keyChip("右键") { session.manager.clickButton(mask: 0x04) }
                keyChip("↑滚") { session.manager.sendWheel(up: true, steps: 2) }
                keyChip("↓滚") { session.manager.sendWheel(up: false, steps: 2) }

                // 粘滞修饰键
                modifierChip("Ctrl", active: $ctrlActive)
                modifierChip("Alt", active: $altActive)
                modifierChip("Win", active: $superActive)

                // 常用快捷键
                keyChip("ESC") {
                    session.manager.sendKeyPress(X11KeySym.escape, modifiers: activeModifiers)
                    consumeModifiersAfterKey()
                }
                keyChip("Tab") {
                    session.manager.sendKeyPress(X11KeySym.tab, modifiers: activeModifiers)
                    consumeModifiersAfterKey()
                }
                keyChip("粘贴") {
                    if let clip = UIPasteboard.general.string, !clip.isEmpty {
                        session.manager.sendClipboardToRemote(clip)
                        session.manager.sendKeyPress(UInt32(UnicodeScalar("v").value), modifiers: [X11KeySym.controlL])
                        showToast("已发送剪贴板并触发 Ctrl+V")
                    }
                }
                keyChip("C+A+Del") {
                    session.manager.sendKeyPress(X11KeySym.delete, modifiers: [X11KeySym.controlL, X11KeySym.altL])
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(AppTheme.surface)
        .overlay(alignment: .top) {
            Divider().overlay(AppTheme.border)
        }
    }

    private func keyChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(AppTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func modifierChip(_ title: String, active: Binding<Bool>) -> some View {
        Button {
            active.wrappedValue.toggle()
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(active.wrappedValue ? .black : AppTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(active.wrappedValue ? AppTheme.accentAmber : AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var statusDotColor: Color {
        if session.manager.state.isConnected { return AppTheme.accentGreen }
        if session.manager.state.isConnecting { return AppTheme.accentAmber }
        return AppTheme.accentRed
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            clipboardToast = text
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if clipboardToast == text {
                withAnimation(.easeInOut(duration: 0.2)) {
                    clipboardToast = nil
                }
            }
        }
    }
}

// MARK: - High-Performance UIKit Canvas (UIScrollView + CoreGraphics Layer + Trackpad/Direct Gestures + Keyboard Input)

private struct VNCCanvasRepresentable: UIViewRepresentable {
    let manager: VNCSessionManager
    let interactionMode: VNCInteractionMode
    @Binding var isKeyboardActive: Bool
    let fitToScreenTrigger: Int
    let zoomOneToOneTrigger: Int
    let onSendText: (String) -> Void
    let onSendSpecialKey: (UInt32) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> VNCCanvasContainerView {
        let view = VNCCanvasContainerView()
        view.coordinator = context.coordinator
        context.coordinator.container = view
        return view
    }

    func updateUIView(_ uiView: VNCCanvasContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.interactionMode = interactionMode
        uiView.updateFrame(
            image: manager.currentImage,
            width: manager.framebufferWidth,
            height: manager.framebufferHeight,
            cursorX: manager.cursorX,
            cursorY: manager.cursorY
        )

        if context.coordinator.lastFitTrigger != fitToScreenTrigger {
            context.coordinator.lastFitTrigger = fitToScreenTrigger
            uiView.fitToScreen(animated: true)
        }
        if context.coordinator.lastOneToOneTrigger != zoomOneToOneTrigger {
            context.coordinator.lastOneToOneTrigger = zoomOneToOneTrigger
            uiView.zoomToOneToOne(animated: true)
        }
        uiView.setKeyboardActive(isKeyboardActive)
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: VNCCanvasRepresentable
        weak var container: VNCCanvasContainerView?
        var lastFitTrigger: Int = 0
        var lastOneToOneTrigger: Int = 0

        init(parent: VNCCanvasRepresentable) {
            self.parent = parent
            self.lastFitTrigger = parent.fitToScreenTrigger
            self.lastOneToOneTrigger = parent.zoomOneToOneTrigger
        }
    }
}

@MainActor
private final class VNCKeyboardBridgeView: UIView, UIKeyInput {
    var onInsertText: ((String) -> Void)?
    var onDeleteBackward: (() -> Void)?
    var onResign: (() -> Void)?

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no

    func insertText(_ text: String) {
        onInsertText?(text)
    }

    func deleteBackward() {
        onDeleteBackward?()
    }

    override func resignFirstResponder() -> Bool {
        let res = super.resignFirstResponder()
        onResign?()
        return res
    }
}

@MainActor
private final class VNCCanvasContainerView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    weak var coordinator: VNCCanvasRepresentable.Coordinator?

    var interactionMode: VNCInteractionMode = .trackpad {
        didSet {
            cursorView.isHidden = (interactionMode != .trackpad)
            trackpadPanGesture.isEnabled = (interactionMode == .trackpad)
            trackpadDragGesture.isEnabled = (interactionMode == .trackpad)
            directLongPressGesture.isEnabled = (interactionMode == .direct)
            scrollView.panGestureRecognizer.minimumNumberOfTouches = (interactionMode == .trackpad) ? 2 : 1
        }
    }

    private let scrollView = UIScrollView()
    private let frameView = UIView()
    private let cursorView = UIView()
    private let keyboardBridge = VNCKeyboardBridgeView()

    private var desktopWidth: Int = 0
    private var desktopHeight: Int = 0
    private var hasPerformedInitialFit = false
    private var lastPanPoint: CGPoint = .zero
    private var lastTwoFingerY: CGFloat = 0

    private lazy var singleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
    private lazy var twoFingerTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
    private lazy var trackpadPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleTrackpadPan(_:)))
    private lazy var trackpadDragGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleTrackpadDrag(_:)))
    private lazy var directLongPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleDirectLongPress(_:)))
    private lazy var twoFingerScrollGesture = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerWheel(_:)))

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black

        scrollView.delegate = self
        scrollView.backgroundColor = .black
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.maximumZoomScale = 4.0
        scrollView.minimumZoomScale = 0.2
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 2
        addSubview(scrollView)

        frameView.layer.contentsGravity = .resize
        frameView.layer.magnificationFilter = .linear
        frameView.layer.minificationFilter = .trilinear
        scrollView.addSubview(frameView)

        // 清晰的虚拟鼠标光标指示器（触控板模式下显示在远程指针位置）
        cursorView.frame = CGRect(x: 0, y: 0, width: 16, height: 16)
        cursorView.backgroundColor = UIColor.white.withAlphaComponent(0.92)
        cursorView.layer.cornerRadius = 8
        cursorView.layer.borderWidth = 2.5
        cursorView.layer.borderColor = UIColor.black.cgColor
        cursorView.isUserInteractionEnabled = false
        frameView.addSubview(cursorView)

        keyboardBridge.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        keyboardBridge.alpha = 0.01
        keyboardBridge.onInsertText = { [weak self] text in
            self?.coordinator?.parent.onSendText(text)
        }
        keyboardBridge.onDeleteBackward = { [weak self] in
            self?.coordinator?.parent.onSendSpecialKey(X11KeySym.backSpace)
        }
        keyboardBridge.onResign = { [weak self] in
            guard let self else { return }
            if self.coordinator?.parent.isKeyboardActive == true {
                self.coordinator?.parent.isKeyboardActive = false
            }
        }
        addSubview(keyboardBridge)

        singleTapGesture.numberOfTapsRequired = 1
        singleTapGesture.numberOfTouchesRequired = 1
        scrollView.addGestureRecognizer(singleTapGesture)

        twoFingerTapGesture.numberOfTapsRequired = 1
        twoFingerTapGesture.numberOfTouchesRequired = 2
        scrollView.addGestureRecognizer(twoFingerTapGesture)

        trackpadPanGesture.minimumNumberOfTouches = 1
        trackpadPanGesture.maximumNumberOfTouches = 1
        trackpadPanGesture.delegate = self
        scrollView.addGestureRecognizer(trackpadPanGesture)

        trackpadDragGesture.minimumPressDuration = 0.35
        trackpadDragGesture.numberOfTouchesRequired = 1
        scrollView.addGestureRecognizer(trackpadDragGesture)

        directLongPressGesture.minimumPressDuration = 0.45
        directLongPressGesture.isEnabled = false
        scrollView.addGestureRecognizer(directLongPressGesture)

        twoFingerScrollGesture.minimumNumberOfTouches = 2
        twoFingerScrollGesture.maximumNumberOfTouches = 2
        twoFingerScrollGesture.delegate = self
        scrollView.addGestureRecognizer(twoFingerScrollGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        if desktopWidth > 0 && desktopHeight > 0 {
            if !hasPerformedInitialFit && bounds.width > 0 && bounds.height > 0 {
                fitToScreen(animated: false)
                hasPerformedInitialFit = true
            } else {
                centerContentIfNeeded()
            }
        }
    }

    func updateFrame(image: CGImage?, width: Int, height: Int, cursorX: Double, cursorY: Double) {
        let sizeChanged = (width != desktopWidth || height != desktopHeight) && width > 0 && height > 0
        if sizeChanged {
            desktopWidth = width
            desktopHeight = height
            frameView.frame = CGRect(x: 0, y: 0, width: width, height: height)
            scrollView.contentSize = CGSize(width: width, height: height)
            hasPerformedInitialFit = false
            if bounds.width > 0 && bounds.height > 0 {
                fitToScreen(animated: false)
                hasPerformedInitialFit = true
            }
        }

        if let image {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frameView.layer.contents = image
            CATransaction.commit()
        }

        updateCursorOverlay(x: cursorX, y: cursorY)
    }

    private func updateCursorOverlay(x: Double, y: Double) {
        let scale = max(scrollView.zoomScale, 0.2)
        let visualSize = 14.0 / scale
        cursorView.bounds = CGRect(x: 0, y: 0, width: visualSize, height: visualSize)
        cursorView.layer.cornerRadius = visualSize / 2
        cursorView.layer.borderWidth = 2.0 / scale
        cursorView.center = CGPoint(x: x, y: y)
    }

    func fitToScreen(animated: Bool) {
        guard desktopWidth > 0, desktopHeight > 0, bounds.width > 0, bounds.height > 0 else { return }
        let scaleX = bounds.width / CGFloat(desktopWidth)
        let scaleY = bounds.height / CGFloat(desktopHeight)
        let fitScale = min(scaleX, scaleY)
        scrollView.minimumZoomScale = min(fitScale * 0.85, 0.25)
        scrollView.maximumZoomScale = max(fitScale * 5.0, 3.0)
        scrollView.setZoomScale(fitScale, animated: animated)
        centerContentIfNeeded()
    }

    func zoomToOneToOne(animated: Bool) {
        guard desktopWidth > 0, desktopHeight > 0 else { return }
        let target = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, 1.0))
        scrollView.setZoomScale(target, animated: animated)
        centerContentIfNeeded()
    }

    func setKeyboardActive(_ active: Bool) {
        if active && !keyboardBridge.isFirstResponder {
            keyboardBridge.becomeFirstResponder()
        } else if !active && keyboardBridge.isFirstResponder {
            keyboardBridge.resignFirstResponder()
        }
    }

    private func centerContentIfNeeded() {
        let boundsSize = scrollView.bounds.size
        var contentsFrame = frameView.frame
        if contentsFrame.size.width < boundsSize.width {
            contentsFrame.origin.x = (boundsSize.width - contentsFrame.size.width) / 2.0
        } else {
            contentsFrame.origin.x = 0
        }
        if contentsFrame.size.height < boundsSize.height {
            contentsFrame.origin.y = (boundsSize.height - contentsFrame.size.height) / 2.0
        } else {
            contentsFrame.origin.y = 0
        }
        frameView.frame = contentsFrame
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        frameView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContentIfNeeded()
        if let mgr = coordinator?.parent.manager {
            updateCursorOverlay(x: mgr.cursorX, y: mgr.cursorY)
        }
    }

    // MARK: - Gestures

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        guard let mgr = coordinator?.parent.manager else { return }
        if interactionMode == .trackpad {
            mgr.clickButton(mask: 0x01)
        } else {
            let pt = gesture.location(in: frameView)
            mgr.clickButton(mask: 0x01, atX: Double(pt.x), atY: Double(pt.y))
        }
    }

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        guard let mgr = coordinator?.parent.manager else { return }
        if interactionMode == .trackpad {
            mgr.clickButton(mask: 0x04)
        } else {
            let pt = gesture.location(in: frameView)
            mgr.clickButton(mask: 0x04, atX: Double(pt.x), atY: Double(pt.y))
        }
    }

    @objc private func handleTrackpadPan(_ gesture: UIPanGestureRecognizer) {
        guard interactionMode == .trackpad, let mgr = coordinator?.parent.manager else { return }
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            lastPanPoint = pt
        case .changed:
            let sensitivity = max(1.1, 1.35 / max(Double(scrollView.zoomScale), 0.3))
            let dx = Double(pt.x - lastPanPoint.x) * sensitivity
            let dy = Double(pt.y - lastPanPoint.y) * sensitivity
            lastPanPoint = pt
            mgr.moveCursorBy(dx: dx, dy: dy)
            updateCursorOverlay(x: mgr.cursorX, y: mgr.cursorY)
        default:
            break
        }
    }

    @objc private func handleTrackpadDrag(_ gesture: UILongPressGestureRecognizer) {
        guard interactionMode == .trackpad, let mgr = coordinator?.parent.manager else { return }
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            lastPanPoint = pt
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            mgr.setLeftButtonDown(true)
        case .changed:
            let sensitivity = max(1.1, 1.35 / max(Double(scrollView.zoomScale), 0.3))
            let dx = Double(pt.x - lastPanPoint.x) * sensitivity
            let dy = Double(pt.y - lastPanPoint.y) * sensitivity
            lastPanPoint = pt
            mgr.moveCursorBy(dx: dx, dy: dy)
            updateCursorOverlay(x: mgr.cursorX, y: mgr.cursorY)
        case .ended, .cancelled, .failed:
            mgr.setLeftButtonDown(false)
        default:
            break
        }
    }

    @objc private func handleDirectLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard interactionMode == .direct, gesture.state == .began, let mgr = coordinator?.parent.manager else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let pt = gesture.location(in: frameView)
        mgr.clickButton(mask: 0x04, atX: Double(pt.x), atY: Double(pt.y))
    }

    @objc private func handleTwoFingerWheel(_ gesture: UIPanGestureRecognizer) {
        // 仅在触控板模式下未大幅缩放时支持双指上下滚轮；放大状态下仍允许双指平移画面
        guard interactionMode == .trackpad, let mgr = coordinator?.parent.manager else { return }
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            lastTwoFingerY = pt.y
        case .changed:
            let dy = pt.y - lastTwoFingerY
            let threshold: CGFloat = 24
            if abs(dy) >= threshold {
                let steps = Int(abs(dy) / threshold)
                mgr.sendWheel(up: dy > 0, steps: min(steps, 3))
                lastTwoFingerY = pt.y
            }
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === twoFingerScrollGesture || otherGestureRecognizer === twoFingerScrollGesture {
            return otherGestureRecognizer === scrollView.panGestureRecognizer || gestureRecognizer === scrollView.panGestureRecognizer
        }
        return false
    }
}
