import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class TerminalSessionRecord: Identifiable {
    let id: UUID
    let hostID: UUID
    var alias: String
    var connectionSubtitle: String
    var ptyMode: PTYResolutionMode
    var fixedDimensions: (cols: Int, rows: Int)?
    var keepAliveInterval: Int
    var autoCommand: String
    var tmuxPrefix: TmuxPrefixKey
    var hostname: String
    var port: Int
    var username: String
    var authType: SSHAuthType
    var sshKeyID: UUID?

    var draftText: String = ""
    var directKeyboardMode: Bool = false
    var isInTmuxScrollMode: Bool = false
    var themeID: String
    var fontSize: Double

    let manager: SSHSessionManager
    let canvasView: LockedTerminalCanvasView
    private(set) var hasInitiatedConnect: Bool = false

    init(host: ServerHost) {
        self.id = host.id
        self.hostID = host.id
        self.alias = host.alias
        self.connectionSubtitle = host.connectionSubtitle
        self.ptyMode = host.ptyMode
        self.fixedDimensions = host.effectiveFixedDimensions
        self.keepAliveInterval = host.keepAliveInterval
        self.autoCommand = host.autoCommand
        self.tmuxPrefix = host.tmuxPrefix
        self.hostname = host.hostname
        self.port = host.port
        self.username = host.username
        self.authType = host.authType
        self.sshKeyID = host.sshKeyID
        self.themeID = host.themeID
        self.fontSize = host.fontSize

        let manager = SSHSessionManager()
        let theme = TerminalTheme.byID(host.themeID)
        let canvas = LockedTerminalCanvasView(
            theme: theme,
            fontSize: CGFloat(host.fontSize),
            fixedDimensions: host.effectiveFixedDimensions
        )
        canvas.tmuxPrefixByte = host.tmuxPrefix.byte
        self.manager = manager
        self.canvasView = canvas

        manager.onOutputBytes = { [weak canvas] bytes in
            canvas?.feed(bytes: bytes)
        }
        canvas.onSendBytes = { [weak manager] bytes in
            manager?.sendRawBytes(bytes)
        }
        canvas.onAdaptiveSizeChanged = { [weak manager] cols, rows in
            manager?.requestResizeIfAllowed(cols: cols, rows: rows)
        }
        canvas.onCanvasReady = { [weak self] cols, rows in
            self?.startConnectionIfNeeded(initialCols: cols, initialRows: rows)
        }
        canvas.onTmuxScrollModeChanged = { [weak self] inScrollMode in
            self?.isInTmuxScrollMode = inScrollMode
        }
    }

    func syncMetadata(from host: ServerHost) {
        alias = host.alias
        connectionSubtitle = host.connectionSubtitle
        hostname = host.hostname
        port = host.port
        username = host.username
        authType = host.authType
        sshKeyID = host.sshKeyID
        autoCommand = host.autoCommand
        tmuxPrefix = host.tmuxPrefix
        canvasView.tmuxPrefixByte = host.tmuxPrefix.byte
        keepAliveInterval = host.keepAliveInterval
    }

    func startConnectionIfNeeded(initialCols: Int, initialRows: Int) {
        guard !hasInitiatedConnect else { return }
        hasInitiatedConnect = true

        let targetCols = fixedDimensions?.cols ?? initialCols
        let targetRows = fixedDimensions?.rows ?? initialRows

        let profile = SSHConnectProfile(
            hostID: hostID,
            alias: alias,
            hostname: hostname,
            port: port,
            username: username,
            authType: authType,
            sshKeyID: sshKeyID,
            keepAliveInterval: keepAliveInterval,
            autoCommand: autoCommand,
            isResolutionLocked: ptyMode.isLocked,
            initialCols: targetCols,
            initialRows: targetRows
        )
        manager.connect(profile: profile)
    }

    func applyTheme(_ newThemeID: String) {
        themeID = newThemeID
        canvasView.applyAppearance(theme: TerminalTheme.byID(newThemeID), fontSize: CGFloat(fontSize))
    }

    func applyTmuxPrefix(_ newPrefix: TmuxPrefixKey) {
        tmuxPrefix = newPrefix
        canvasView.tmuxPrefixByte = newPrefix.byte
    }

    func applyFontSize(_ newSize: Double) {
        fontSize = newSize
        canvasView.applyAppearance(theme: TerminalTheme.byID(themeID), fontSize: CGFloat(newSize))
    }

    func setDirectKeyboard(_ enabled: Bool) {
        directKeyboardMode = enabled
        canvasView.setDirectKeyboardActive(enabled)
    }

    func exitTmuxScrollMode() {
        canvasView.exitTmuxCopyModeIfNeeded()
        isInTmuxScrollMode = false
    }

    func sendPromptHandlingTmuxScroll(_ text: String) {
        if isInTmuxScrollMode {
            canvasView.exitTmuxCopyModeIfNeeded()
            isInTmuxScrollMode = false
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                self?.manager.sendComposedPrompt(text, useBracketedPaste: true, appendEnter: true)
            }
        } else {
            manager.sendComposedPrompt(text, useBracketedPaste: true, appendEnter: true)
        }
    }

    func detachKeyboardForMinimize() {
        canvasView.setDirectKeyboardActive(false)
    }

    func closeAndTearDown() {
        manager.disconnect()
        canvasView.removeFromSuperview()
        canvasView.tearDown()
    }
}

@MainActor
@Observable
final class SessionStore {
    private(set) var sessions: [TerminalSessionRecord] = []

    var hasAnySession: Bool {
        !sessions.isEmpty
    }

    func session(for hostID: UUID) -> TerminalSessionRecord? {
        sessions.first(where: { $0.hostID == hostID })
    }

    func openOrReuseSession(for host: ServerHost) -> TerminalSessionRecord {
        BackgroundKeepAliveManager.shared.saveLastActiveHostID(host.id)
        if let existing = session(for: host.id) {
            existing.syncMetadata(from: host)
            if case .disconnected = existing.manager.state {
                existing.manager.reconnect(silent: true)
            } else if case .failed = existing.manager.state {
                existing.manager.reconnect(silent: true)
            }
            return existing
        }
        let record = TerminalSessionRecord(host: host)
        sessions.insert(record, at: 0)
        return record
    }

    func closeSession(hostID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.hostID == hostID }) else { return }
        let removed = sessions.remove(at: index)
        removed.closeAndTearDown()

        if BackgroundKeepAliveManager.shared.loadLastActiveHostID() == hostID {
            BackgroundKeepAliveManager.shared.saveLastActiveHostID(sessions.first?.hostID)
        }
        if sessions.isEmpty {
            BackgroundKeepAliveManager.shared.stopKeepingAlive()
        }
    }

    func closeAllSessions() {
        let all = sessions
        sessions.removeAll()
        for record in all {
            record.closeAndTearDown()
        }
        BackgroundKeepAliveManager.shared.saveLastActiveHostID(nil)
        BackgroundKeepAliveManager.shared.stopKeepingAlive()
    }

    func handleAppDidEnterBackground() {
        BackgroundKeepAliveManager.shared.handleDidEnterBackground(hasActiveSessions: !sessions.isEmpty)
    }

    func handleAppDidBecomeActive() {
        let elapsed = BackgroundKeepAliveManager.shared.handleDidBecomeActive()
        EmbeddedTailscaleManager.shared.startIfEnabled()
        guard !sessions.isEmpty else { return }
        for record in sessions {
            record.manager.probeAndRecoverIfNeeded(backgroundElapsed: elapsed)
        }
    }
}
