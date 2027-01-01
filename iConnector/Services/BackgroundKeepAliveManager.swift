import Foundation
import AVFoundation
import Observation
import UIKit

enum BackgroundKeepAliveOption: Int, CaseIterable, Identifiable {
    case off = 0
    case tenMinutes = 10
    case fifteenMinutes = 15
    case thirtyMinutes = 30
    case sixtyMinutes = 60
    case unlimited = -1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭（省电，切回自动重连）"
        case .tenMinutes: return "10 分钟"
        case .fifteenMinutes: return "15 分钟（推荐）"
        case .thirtyMinutes: return "30 分钟"
        case .sixtyMinutes: return "60 分钟"
        case .unlimited: return "不限时（直到关闭会话）"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "关闭"
        case .tenMinutes: return "10m"
        case .fifteenMinutes: return "15m"
        case .thirtyMinutes: return "30m"
        case .sixtyMinutes: return "60m"
        case .unlimited: return "持续"
        }
    }
}

/// 利用零音量静音音频轨（`.mixWithOthers`，绝不打断音乐/播客/通话）+ 自动超时释放，
/// 让 iConnector 在切后台期间保持 `tsnet` 与 SSH 连接不断开。
@MainActor
@Observable
final class BackgroundKeepAliveManager {
    static let shared = BackgroundKeepAliveManager()

    private static let optionKey = "iconnector.keepAlive.optionMinutes"
    private static let autoRestoreKey = "iconnector.session.autoRestoreLast"
    private static let lastHostIDKey = "iconnector.session.lastActiveHostID"

    var keepAliveOption: BackgroundKeepAliveOption {
        didSet {
            UserDefaults.standard.set(keepAliveOption.rawValue, forKey: Self.optionKey)
            if keepAliveOption == .off {
                stopKeepingAlive()
            }
        }
    }

    var autoRestoreLastSession: Bool {
        didSet {
            UserDefaults.standard.set(autoRestoreLastSession, forKey: Self.autoRestoreKey)
        }
    }

    private(set) var isKeepingAliveInBackground: Bool = false
    private(set) var lastBackgroundEnteredAt: Date?

    private var audioEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var timeoutTask: Task<Void, Never>?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var shouldKeepAliveWhenBackgrounded = false

    private init() {
        if UserDefaults.standard.object(forKey: Self.optionKey) == nil {
            self.keepAliveOption = .fifteenMinutes
            UserDefaults.standard.set(BackgroundKeepAliveOption.fifteenMinutes.rawValue, forKey: Self.optionKey)
        } else {
            let raw = UserDefaults.standard.integer(forKey: Self.optionKey)
            self.keepAliveOption = BackgroundKeepAliveOption(rawValue: raw) ?? .fifteenMinutes
        }

        if UserDefaults.standard.object(forKey: Self.autoRestoreKey) == nil {
            self.autoRestoreLastSession = true
            UserDefaults.standard.set(true, forKey: Self.autoRestoreKey)
        } else {
            self.autoRestoreLastSession = UserDefaults.standard.bool(forKey: Self.autoRestoreKey)
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = typeValue.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            Task { @MainActor in
                self.handleAudioInterruption(type: type)
            }
        }
    }

    // MARK: - Last Active Host Persistence

    func saveLastActiveHostID(_ hostID: UUID?) {
        if let hostID {
            UserDefaults.standard.set(hostID.uuidString, forKey: Self.lastHostIDKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.lastHostIDKey)
        }
    }

    func loadLastActiveHostID() -> UUID? {
        guard let str = UserDefaults.standard.string(forKey: Self.lastHostIDKey) else { return nil }
        return UUID(uuidString: str)
    }

    // MARK: - Scene Lifecycle Hooks

    func handleDidEnterBackground(hasActiveSessions: Bool) {
        lastBackgroundEnteredAt = Date()
        shouldKeepAliveWhenBackgrounded = hasActiveSessions && keepAliveOption != .off

        guard hasActiveSessions else {
            stopKeepingAlive()
            return
        }

        // 先申请短时后台任务缓冲（即使用户关闭了静音保活，也能撑过 ~30s 短切）
        beginShortBackgroundTask()

        guard keepAliveOption != .off else { return }
        startSilentAudioEngine()
        scheduleAutoStopIfNeeded()
    }

    /// 返回本次在后台停留的秒数，并立即关闭前台不需要的静音引擎
    @discardableResult
    func handleDidBecomeActive() -> TimeInterval {
        shouldKeepAliveWhenBackgrounded = false
        let elapsed = lastBackgroundEnteredAt.map { Date().timeIntervalSince($0) } ?? 0
        lastBackgroundEnteredAt = nil
        stopKeepingAlive()
        return elapsed
    }

    func stopKeepingAlive() {
        timeoutTask?.cancel()
        timeoutTask = nil
        stopSilentAudioEngine()
        endShortBackgroundTask()
        isKeepingAliveInBackground = false
    }

    // MARK: - Silent Audio Engine (Zero-Volume PCM, Mix With Others)

    private func startSilentAudioEngine() {
        guard !isKeepingAliveInBackground else { return }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                for buffer in abl {
                    if let data = buffer.mData {
                        memset(data, 0, Int(buffer.mDataByteSize))
                    }
                }
                return noErr
            }

            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0.0
            try engine.start()

            self.audioEngine = engine
            self.sourceNode = node
            self.isKeepingAliveInBackground = true
        } catch {
            // 静音保活启动失败时静默降级为前台自动重连，不影响正常使用
            isKeepingAliveInBackground = false
        }
    }

    private func stopSilentAudioEngine() {
        if let engine = audioEngine {
            engine.stop()
            if let node = sourceNode {
                engine.detach(node)
            }
        }
        audioEngine = nil
        sourceNode = nil

        if isKeepingAliveInBackground {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func scheduleAutoStopIfNeeded() {
        timeoutTask?.cancel()
        timeoutTask = nil

        let minutes = keepAliveOption.rawValue
        guard minutes > 0 else { return }

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled else { return }
            self?.stopKeepingAlive()
        }
    }

    private func beginShortBackgroundTask() {
        endShortBackgroundTask()
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "iConnector-SSH-KeepAlive") { [weak self] in
            Task { @MainActor in
                self?.endShortBackgroundTask()
            }
        }
    }

    private func endShortBackgroundTask() {
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    private func handleAudioInterruption(type: AVAudioSession.InterruptionType?) {
        guard let type else { return }
        switch type {
        case .began:
            // 被电话/语音打断时暂停引擎，礼貌让出音频
            audioEngine?.pause()
        case .ended:
            if shouldKeepAliveWhenBackgrounded && keepAliveOption != .off {
                try? AVAudioSession.sharedInstance().setActive(true)
                try? audioEngine?.start()
            }
        @unknown default:
            break
        }
    }
}
