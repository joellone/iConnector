import Foundation
import SwiftData

enum SSHAuthType: String, Codable, CaseIterable, Identifiable {
    case privateKey = "privateKey"
    case password = "password"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .privateKey: return "SSH 私钥"
        case .password: return "密码"
        }
    }
}

enum TmuxPrefixKey: String, Codable, CaseIterable, Identifiable {
    case ctrlD = "ctrlD"
    case ctrlB = "ctrlB"
    case ctrlA = "ctrlA"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ctrlD: return "Ctrl+D"
        case .ctrlB: return "Ctrl+B"
        case .ctrlA: return "Ctrl+A"
        }
    }

    var byte: UInt8 {
        switch self {
        case .ctrlD: return 0x04
        case .ctrlB: return 0x02
        case .ctrlA: return 0x01
        }
    }
}

enum PTYResolutionMode: String, Codable, CaseIterable, Identifiable {
    case fixed100x40 = "fixed100x40"
    case fixed80x40 = "fixed80x40"
    case fixed120x45 = "fixed120x45"
    case customFixed = "customFixed"
    case adaptive = "adaptive"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fixed100x40: return "固定 100×40（推荐 Agent/tmux）"
        case .fixed80x40: return "固定 80×40（紧凑防刷屏）"
        case .fixed120x45: return "固定 120×45（宽屏对齐桌面）"
        case .customFixed: return "自定义固定分辨率"
        case .adaptive: return "跟随屏幕（抑制键盘 resize）"
        }
    }

    var shortBadge: String {
        switch self {
        case .fixed100x40: return "100×40 锁定"
        case .fixed80x40: return "80×40 锁定"
        case .fixed120x45: return "120×45 锁定"
        case .customFixed: return "自定义锁定"
        case .adaptive: return "自适应"
        }
    }

    var isLocked: Bool {
        self != .adaptive
    }
}

@Model
final class ServerHost {
    var id: UUID
    var alias: String
    var hostname: String
    var port: Int
    var username: String
    var authTypeRaw: String
    var sshKeyID: UUID?
    var ptyModeRaw: String
    var fixedCols: Int
    var fixedRows: Int
    var autoCommand: String
    var tmuxPrefixRaw: String = TmuxPrefixKey.ctrlD.rawValue
    var keepAliveInterval: Int
    var themeID: String
    var fontSize: Double
    var notes: String
    var lastConnectedAt: Date?
    var createdAt: Date

    init(
        id: UUID = UUID(),
        alias: String,
        hostname: String,
        port: Int = 22,
        username: String,
        authType: SSHAuthType = .privateKey,
        sshKeyID: UUID? = nil,
        ptyMode: PTYResolutionMode = .fixed100x40,
        fixedCols: Int = 100,
        fixedRows: Int = 40,
        autoCommand: String = "",
        tmuxPrefix: TmuxPrefixKey = .ctrlD,
        keepAliveInterval: Int = 30,
        themeID: String = TerminalTheme.termiusDark.id,
        fontSize: Double = 12,
        notes: String = "",
        lastConnectedAt: Date? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.alias = alias
        self.hostname = hostname
        self.port = port
        self.username = username
        self.authTypeRaw = authType.rawValue
        self.sshKeyID = sshKeyID
        self.ptyModeRaw = ptyMode.rawValue
        self.fixedCols = fixedCols
        self.fixedRows = fixedRows
        self.autoCommand = autoCommand
        self.tmuxPrefixRaw = tmuxPrefix.rawValue
        self.keepAliveInterval = keepAliveInterval
        self.themeID = themeID
        self.fontSize = fontSize
        self.notes = notes
        self.lastConnectedAt = lastConnectedAt
        self.createdAt = createdAt
    }

    var authType: SSHAuthType {
        get { SSHAuthType(rawValue: authTypeRaw) ?? .privateKey }
        set { authTypeRaw = newValue.rawValue }
    }

    var ptyMode: PTYResolutionMode {
        get { PTYResolutionMode(rawValue: ptyModeRaw) ?? .fixed100x40 }
        set { ptyModeRaw = newValue.rawValue }
    }

    var tmuxPrefix: TmuxPrefixKey {
        get { TmuxPrefixKey(rawValue: tmuxPrefixRaw) ?? .ctrlD }
        set { tmuxPrefixRaw = newValue.rawValue }
    }

    var effectiveFixedDimensions: (cols: Int, rows: Int)? {
        switch ptyMode {
        case .fixed100x40: return (100, 40)
        case .fixed80x40: return (80, 40)
        case .fixed120x45: return (120, 45)
        case .customFixed: return (max(40, fixedCols), max(16, fixedRows))
        case .adaptive: return nil
        }
    }

    var resolutionBadgeText: String {
        if let dims = effectiveFixedDimensions {
            return "\(dims.cols)×\(dims.rows) 锁定"
        }
        return "自适应"
    }

    var connectionSubtitle: String {
        if port == 22 {
            return "\(username)@\(hostname)"
        }
        return "\(username)@\(hostname):\(port)"
    }

    var isTailscaleAddress: Bool {
        hostname.hasPrefix("100.") || hostname.hasSuffix(".ts.net")
    }
}
