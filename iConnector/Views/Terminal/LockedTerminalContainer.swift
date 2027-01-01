import SwiftUI
import UIKit
import SwiftTerm

/// 将持久化的 `LockedTerminalCanvasView` 挂载到 SwiftUI 视图层级中。
/// 最小化关闭页面时仅将画布从临时容器移除，不销毁 `TerminalView`、不断开连接，
/// 再次进入时原样瞬时恢复全部输出与滚动位置。
struct PersistentTerminalViewContainer: UIViewRepresentable {
    let canvasView: LockedTerminalCanvasView
    let directKeyboardMode: Bool

    func makeUIView(context: Context) -> TerminalMountHostView {
        let host = TerminalMountHostView(canvasView: canvasView)
        canvasView.updateDirectInputInteraction(enabled: directKeyboardMode)
        return host
    }

    func updateUIView(_ uiView: TerminalMountHostView, context: Context) {
        uiView.mountIfNeeded(canvasView)
        canvasView.updateDirectInputInteraction(enabled: directKeyboardMode)
    }

    static func dismantleUIView(_ uiView: TerminalMountHostView, coordinator: ()) {
        uiView.detachCanvasWithoutDestroying()
    }
}

@MainActor
final class TerminalMountHostView: UIView {
    private weak var mountedCanvas: LockedTerminalCanvasView?

    init(canvasView: LockedTerminalCanvasView) {
        super.init(frame: .zero)
        backgroundColor = canvasView.backgroundColor
        mountIfNeeded(canvasView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func mountIfNeeded(_ canvas: LockedTerminalCanvasView) {
        backgroundColor = canvas.backgroundColor
        if canvas.superview !== self {
            canvas.removeFromSuperview()
            canvas.translatesAutoresizingMaskIntoConstraints = true
            canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            canvas.frame = bounds
            addSubview(canvas)
            mountedCanvas = canvas
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let canvas = mountedCanvas, canvas.superview === self, canvas.frame != bounds {
            canvas.frame = bounds
        }
    }

    func detachCanvasWithoutDestroying() {
        if let canvas = mountedCanvas, canvas.superview === self {
            canvas.removeFromSuperview()
        }
        mountedCanvas = nil
    }
}

/// 核心防刷屏容器：
/// - 锁定模式下，内部 SwiftTerm TerminalView 的 frame/bounds 尺寸严格固定在目标 cols×rows 对应的像素画布上，
///   外层 UIScrollView 负责双指缩放、适配屏宽与流畅平移。
/// - 当系统键盘弹出或收起时，仅外层 viewport 变化，内部 TerminalView 尺寸零变动 -> 零 SIGWINCH、零重绘刷屏！
@MainActor
final class LockedTerminalCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate, TerminalViewDelegate {
    var onSendBytes: (([UInt8]) -> Void)?
    var onAdaptiveSizeChanged: ((Int, Int) -> Void)?
    var onCanvasReady: ((Int, Int) -> Void)?
    var onTmuxScrollModeChanged: ((Bool) -> Void)?
    var onOpenLink: ((String) -> Void)?
    var tmuxPrefixByte: UInt8 = TmuxPrefixKey.ctrlD.byte

    private let scrollView = UIScrollView()
    private let terminalView = TerminalView(frame: CGRect(x: 0, y: 0, width: 720, height: 640))
    private lazy var twoFingerScrollPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerScroll(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        pan.delegate = self
        return pan
    }()

    private var currentTheme: TerminalTheme
    private var currentFontSize: CGFloat
    private var fixedDimensions: (cols: Int, rows: Int)?
    private var directInputEnabled = false
    private var hasNotifiedReady = false
    private var lastViewportWidth: CGFloat = 0
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var keyboardVisible = false

    // 双指翻页状态
    private enum TwoFingerMode {
        case undecided
        case tmuxScroll
        case pinchOrPan
    }
    private var twoFingerMode: TwoFingerMode = .undecided
    private var initialPinchDistance: CGFloat = 0
    private var accumulatedScrollY: CGFloat = 0
    private var inFallbackTmuxCopyMode = false
    private var pendingCopyModeReady = false
    private let scrollHaptic = UIImpactFeedbackGenerator(style: .light)

    init(theme: TerminalTheme, fontSize: CGFloat, fixedDimensions: (cols: Int, rows: Int)?) {
        self.currentTheme = theme
        self.currentFontSize = fontSize
        self.fixedDimensions = fixedDimensions
        super.init(frame: .zero)
        setupHierarchy()
        applyAppearance(theme: theme, fontSize: fontSize)
        configureCanvasGeometry()
        observeKeyboard()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setupHierarchy() {
        backgroundColor = currentTheme.backgroundColor

        scrollView.delegate = self
        scrollView.backgroundColor = currentTheme.backgroundColor
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.indicatorStyle = .white
        scrollView.bounces = true
        scrollView.bouncesZoom = true
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addGestureRecognizer(twoFingerScrollPan)
        addSubview(scrollView)

        terminalView.terminalDelegate = self
        terminalView.keyboardAppearance = .dark
        terminalView.autocorrectionType = .no
        terminalView.autocapitalizationType = .none
        terminalView.spellCheckingType = .no
        terminalView.smartQuotesType = .no
        terminalView.smartDashesType = .no
        terminalView.smartInsertDeleteType = .no
        terminalView.allowMouseReporting = false
        terminalView.inputAccessoryView = nil
        scrollView.addSubview(terminalView)
    }

    private func observeKeyboard() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardWillShow),
            name: UIResponder.keyboardWillShowNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardWillHide),
            name: UIResponder.keyboardWillHideNotification,
            object: nil
        )
    }

    @objc private func handleKeyboardWillShow() {
        keyboardVisible = true
    }

    @objc private func handleKeyboardWillHide() {
        keyboardVisible = false
    }

    func applyAppearance(theme: TerminalTheme, fontSize: CGFloat) {
        let clampedFont = max(8, min(22, fontSize))
        let themeChanged = theme.id != currentTheme.id
        let fontChanged = abs(clampedFont - currentFontSize) > 0.25

        currentTheme = theme
        currentFontSize = clampedFont

        backgroundColor = theme.backgroundColor
        scrollView.backgroundColor = theme.backgroundColor

        if themeChanged || !hasNotifiedReady {
            terminalView.nativeBackgroundColor = theme.backgroundColor
            terminalView.nativeForegroundColor = theme.foregroundColor
            terminalView.caretColor = theme.cursorColor
            terminalView.selectedTextBackgroundColor = theme.selectionColor
            terminalView.installColors(theme.swiftTermColors)
        }

        if fontChanged || !hasNotifiedReady {
            terminalView.font = UIFont.monospacedSystemFont(ofSize: clampedFont, weight: .regular)
            if fixedDimensions != nil {
                configureCanvasGeometry()
                resetZoomToFitWidth(animated: false)
            }
        }
    }

    func applyFixedDimensions(_ newFixed: (cols: Int, rows: Int)?) {
        let changed: Bool
        switch (fixedDimensions, newFixed) {
        case (nil, nil):
            changed = false
        case let (.some(a), .some(b)):
            changed = a.cols != b.cols || a.rows != b.rows
        default:
            changed = true
        }
        guard changed else { return }
        fixedDimensions = newFixed
        configureCanvasGeometry()
        resetZoomToFitWidth(animated: false)
    }

    func updateDirectInputInteraction(enabled: Bool) {
        directInputEnabled = enabled
        // 对话栏模式下禁用 terminalView 直接点击抢焦点，外层 scrollView 依然流畅缩放与滑动。
        terminalView.isUserInteractionEnabled = enabled
        if !enabled && terminalView.isFirstResponder {
            _ = terminalView.resignFirstResponder()
        }
    }

    func setDirectKeyboardActive(_ active: Bool) {
        updateDirectInputInteraction(enabled: active)
        if active {
            _ = terminalView.becomeFirstResponder()
        } else {
            _ = terminalView.resignFirstResponder()
        }
    }

    func feed(bytes: [UInt8]) {
        terminalView.feed(byteArray: bytes[...])
    }

    func currentGridDimensions() -> (cols: Int, rows: Int) {
        if let fixed = fixedDimensions {
            return fixed
        }
        let dims = terminalView.terminalDimensions
        return (max(40, dims.cols), max(16, dims.rows))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }

        scrollView.frame = bounds

        if fixedDimensions != nil {
            // 仅在屏幕宽度真正变化（如首次布局或横竖屏旋转）时更新适应屏宽的缩放比例，
            // 键盘弹起/收起只改变 bounds.height，绝对不触碰 terminalView.bounds.size！
            let widthChanged = abs(bounds.width - lastViewportWidth) > 1.0
            if widthChanged {
                lastViewportWidth = bounds.width
                configureCanvasGeometry()
                resetZoomToFitWidth(animated: false)
            }
        } else {
            scrollView.minimumZoomScale = 1.0
            scrollView.maximumZoomScale = 1.0
            scrollView.zoomScale = 1.0
            if !keyboardVisible {
                if terminalView.frame.size != bounds.size {
                    terminalView.frame = CGRect(origin: .zero, size: bounds.size)
                    scrollView.contentSize = bounds.size
                }
            } else {
                // 键盘弹起时保持原有高度，只让外层 scrollView 滚动，避免触发 SIGWINCH
                let keptHeight = max(terminalView.frame.height, bounds.height)
                if abs(terminalView.frame.width - bounds.width) > 1.0 {
                    terminalView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: keptHeight)
                }
                scrollView.contentSize = terminalView.frame.size
            }
        }

        if !hasNotifiedReady {
            hasNotifiedReady = true
            let dims = currentGridDimensions()
            onCanvasReady?(dims.cols, dims.rows)
        }
    }

    private func configureCanvasGeometry() {
        guard let fixed = fixedDimensions else { return }

        let font = UIFont.monospacedSystemFont(ofSize: currentFontSize, weight: .regular)
        let sampleWidth = ("W" as NSString).size(withAttributes: [.font: font]).width
        let cellWidth = max(5.0, sampleWidth)
        let cellHeight = max(10.0, ceil(font.lineHeight))

        var targetWidth = ceil(cellWidth * CGFloat(fixed.cols)) + 2
        var targetHeight = ceil(cellHeight * CGFloat(fixed.rows)) + 2

        let savedZoom = scrollView.zoomScale
        scrollView.zoomScale = 1.0
        terminalView.transform = .identity
        terminalView.frame = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        terminalView.layoutIfNeeded()

        // 依据 SwiftTerm 内部真实网格结果做一次精确校准，确保渲染列/行数精准匹配锁定值。
        let actual = terminalView.terminalDimensions
        if actual.cols > 0, actual.rows > 0, (actual.cols != fixed.cols || actual.rows != fixed.rows) {
            let refinedCellW = targetWidth / CGFloat(actual.cols)
            let refinedCellH = targetHeight / CGFloat(actual.rows)
            targetWidth = ceil(refinedCellW * CGFloat(fixed.cols)) + 2
            targetHeight = ceil(refinedCellH * CGFloat(fixed.rows)) + 2
            terminalView.frame = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            terminalView.layoutIfNeeded()
        }

        scrollView.contentSize = terminalView.frame.size
        updateZoomBounds()
        if savedZoom >= scrollView.minimumZoomScale && savedZoom <= scrollView.maximumZoomScale {
            scrollView.zoomScale = savedZoom
        }
    }

    private func updateZoomBounds() {
        guard bounds.width > 0, terminalView.bounds.width > 0 else { return }
        let fitScale = min(1.0, bounds.width / terminalView.bounds.width)
        scrollView.minimumZoomScale = max(0.35, min(fitScale * 0.85, 1.0))
        scrollView.maximumZoomScale = 2.4
    }

    func resetZoomToFitWidth(animated: Bool) {
        guard fixedDimensions != nil, bounds.width > 0, terminalView.bounds.width > 0 else { return }
        updateZoomBounds()
        let fitScale = min(1.0, bounds.width / terminalView.bounds.width)
        scrollView.setZoomScale(fitScale, animated: animated)
        scrollView.setContentOffset(.zero, animated: animated)
    }

    func tearDown() {
        resizeDebounceWorkItem?.cancel()
        terminalView.terminalDelegate = nil
        _ = terminalView.updateUiClosed()
    }

    func exitTmuxCopyModeIfNeeded() {
        guard inFallbackTmuxCopyMode else { return }
        inFallbackTmuxCopyMode = false
        pendingCopyModeReady = false
        onSendBytes?([UInt8(ascii: "q")])
        onTmuxScrollModeChanged?(false)
    }

    func markTmuxCopyModeExitedExternally() {
        if inFallbackTmuxCopyMode {
            inFallbackTmuxCopyMode = false
            pendingCopyModeReady = false
            onTmuxScrollModeChanged?(false)
        }
    }

    // MARK: - Two-Finger tmux Paging Gesture

    private func touchDistance(for gesture: UIGestureRecognizer) -> CGFloat? {
        guard gesture.numberOfTouches >= 2 else { return nil }
        let p0 = gesture.location(ofTouch: 0, in: self)
        let p1 = gesture.location(ofTouch: 1, in: self)
        return hypot(p1.x - p0.x, p1.y - p0.y)
    }

    @objc private func handleTwoFingerScroll(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            twoFingerMode = .undecided
            initialPinchDistance = touchDistance(for: gesture) ?? 0
            accumulatedScrollY = 0

        case .changed:
            let translation = gesture.translation(in: self)

            if twoFingerMode == .undecided {
                let currentDist = touchDistance(for: gesture) ?? initialPinchDistance
                let pinchDelta = abs(currentDist - initialPinchDistance)
                let absY = abs(translation.y)
                let absX = abs(translation.x)

                // 两指间距变化明显 -> 优先让给双指捏合缩放
                if pinchDelta > 20 {
                    twoFingerMode = .pinchOrPan
                    return
                }

                // 两指平行纵向滑动明显 -> 锁定为 tmux 翻页模式，临时抑制 scrollView 缩放/拖动
                if absY > 14 && absY > absX * 1.15 {
                    twoFingerMode = .tmuxScroll
                    cancelScrollViewTwoFingerGesturesTemporarily()
                    scrollHaptic.impactOccurred(intensity: 0.55)
                    gesture.setTranslation(.zero, in: self)
                    accumulatedScrollY = 0
                } else if absX > 22 && absX > absY * 1.3 {
                    twoFingerMode = .pinchOrPan
                }
                return
            }

            guard twoFingerMode == .tmuxScroll else { return }

            let deltaY = translation.y
            gesture.setTranslation(.zero, in: self)
            accumulatedScrollY += deltaY

            // 自然滚动方向：双指向下拉(deltaY > 0) = 向上看历史(scrollUp)；双指向上推(deltaY < 0) = 向下回最新(scrollDown)
            let stepPoints: CGFloat = 24
            let rawSteps = Int(accumulatedScrollY / stepPoints)
            if rawSteps != 0 {
                accumulatedScrollY -= CGFloat(rawSteps) * stepPoints
                let isScrollUp = rawSteps > 0
                let count = min(abs(rawSteps), 6)
                dispatchRemoteScroll(isScrollUp: isScrollUp, steps: count)
            }

        case .ended, .cancelled, .failed:
            if twoFingerMode == .tmuxScroll {
                // 快速轻甩（flick）时额外补一页 PageUp / PageDown，长日志翻页更爽
                let velocityY = gesture.velocity(in: self).y
                if abs(velocityY) > 1350 {
                    dispatchRemotePageJump(isPageUp: velocityY > 0)
                }
            }
            twoFingerMode = .undecided
            accumulatedScrollY = 0

        default:
            break
        }
    }

    private func cancelScrollViewTwoFingerGesturesTemporarily() {
        if let pinch = scrollView.pinchGestureRecognizer, pinch.isEnabled {
            pinch.isEnabled = false
            pinch.isEnabled = true
        }
        if scrollView.panGestureRecognizer.isEnabled {
            scrollView.panGestureRecognizer.isEnabled = false
            scrollView.panGestureRecognizer.isEnabled = true
        }
    }

    private func dispatchRemoteScroll(isScrollUp: Bool, steps: Int) {
        let snapshot = terminalView.terminalInputStateSnapshot()
        let dims = currentGridDimensions()
        let centerCol = max(1, dims.cols / 2)
        let centerRow = max(1, dims.rows / 2)

        // 优先走原生终端鼠标滚轮协议（如果 tmux 开启了 `set -g mouse on` 或 Antigravity 支持滚轮）
        if let snapshot, snapshot.mouseMode != .off {
            let button = isScrollUp ? 4 : 5
            for _ in 0..<steps {
                terminalView.sendMouseEvent(
                    button: button,
                    release: false,
                    col: centerCol,
                    row: centerRow
                )
            }
            return
        }

        // 否则无缝自动走 tmux Copy Mode（<prefix> [ + 方向键滚动）
        if !inFallbackTmuxCopyMode {
            // 仅在向上翻看历史时自动进入 copy-mode
            guard isScrollUp else { return }
            inFallbackTmuxCopyMode = true
            pendingCopyModeReady = true
            onSendBytes?([tmuxPrefixByte, UInt8(ascii: "[")])
            onTmuxScrollModeChanged?(true)

            let lineMoves = steps * 3
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self, self.inFallbackTmuxCopyMode else { return }
                self.pendingCopyModeReady = false
                self.sendCopyModeLines(isUp: true, lines: lineMoves)
            }
            return
        }

        guard !pendingCopyModeReady else { return }
        sendCopyModeLines(isUp: isScrollUp, lines: steps * 3)
    }

    private func dispatchRemotePageJump(isPageUp: Bool) {
        let snapshot = terminalView.terminalInputStateSnapshot()
        let dims = currentGridDimensions()
        let centerCol = max(1, dims.cols / 2)
        let centerRow = max(1, dims.rows / 2)

        if let snapshot, snapshot.mouseMode != .off {
            let button = isPageUp ? 4 : 5
            for _ in 0..<6 {
                terminalView.sendMouseEvent(button: button, release: false, col: centerCol, row: centerRow)
            }
            return
        }

        if inFallbackTmuxCopyMode && !pendingCopyModeReady {
            let seq = isPageUp ? "\u{1B}[5~" : "\u{1B}[6~"
            onSendBytes?(Array(seq.utf8))
        }
    }

    private func sendCopyModeLines(isUp: Bool, lines: Int) {
        let unit = isUp ? "\u{1B}[A" : "\u{1B}[B"
        let payload = String(repeating: unit, count: max(1, min(lines, 18)))
        onSendBytes?(Array(payload.utf8))
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer === twoFingerScrollPan {
            return otherGestureRecognizer === scrollView.pinchGestureRecognizer
                || otherGestureRecognizer === scrollView.panGestureRecognizer
        }
        return false
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        fixedDimensions != nil ? terminalView : nil
    }

    // MARK: - TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard fixedDimensions == nil, !keyboardVisible else { return }
        resizeDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.onAdaptiveSizeChanged?(newCols, newRows)
        }
        resizeDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onSendBytes?(Array(data))
    }

    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        onOpenLink?(request.link)
    }
    func bell(source: TerminalView) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        if let str = String(data: content, encoding: .utf8) {
            UIPasteboard.general.string = str
        }
    }

    func clipboardRead(source: TerminalView) -> Data? {
        UIPasteboard.general.string?.data(using: .utf8)
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
