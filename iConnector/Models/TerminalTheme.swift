import Foundation
import SwiftTerm
import UIKit

struct TerminalTheme: Identifiable, Hashable {
    let id: String
    let name: String
    let backgroundHex: UInt32
    let foregroundHex: UInt32
    let cursorHex: UInt32
    let selectionHex: UInt32
    let ansiHexes: [UInt32]

    var backgroundColor: UIColor { UIColor(hex: backgroundHex) }
    var foregroundColor: UIColor { UIColor(hex: foregroundHex) }
    var cursorColor: UIColor { UIColor(hex: cursorHex) }
    var selectionColor: UIColor { UIColor(hex: selectionHex, alpha: 0.35) }

    var swiftTermColors: [SwiftTerm.Color] {
        ansiHexes.map { Self.makeSwiftTermColor(hex: $0) }
    }

    private static func makeSwiftTermColor(hex: UInt32) -> SwiftTerm.Color {
        let r = UInt16(((hex >> 16) & 0xFF) * 257)
        let g = UInt16(((hex >> 8) & 0xFF) * 257)
        let b = UInt16((hex & 0xFF) * 257)
        return SwiftTerm.Color(red: r, green: g, blue: b)
    }

    static let termiusDark = TerminalTheme(
        id: "termius-dark",
        name: "Termius Dark",
        backgroundHex: 0x0F111A,
        foregroundHex: 0xE2E8F0,
        cursorHex: 0x10B981,
        selectionHex: 0x2563EB,
        ansiHexes: [
            0x1E2233, 0xF87171, 0x34D399, 0xFBBF24,
            0x60A5FA, 0xC084FC, 0x22D3EE, 0xCBD5E1,
            0x475569, 0xFCA5A5, 0x6EE7B7, 0xFDE68A,
            0x93C5FD, 0xD8B4FE, 0x67E8F9, 0xF8FAFC
        ]
    )

    static let tokyoNight = TerminalTheme(
        id: "tokyo-night",
        name: "Tokyo Night",
        backgroundHex: 0x1A1B26,
        foregroundHex: 0xC0CAF5,
        cursorHex: 0x7AA2F7,
        selectionHex: 0x33467C,
        ansiHexes: [
            0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68,
            0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
            0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68,
            0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5
        ]
    )

    static let dracula = TerminalTheme(
        id: "dracula",
        name: "Dracula",
        backgroundHex: 0x1E1F29,
        foregroundHex: 0xF8F8F2,
        cursorHex: 0x50FA7B,
        selectionHex: 0x44475A,
        ansiHexes: [
            0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C,
            0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
            0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5,
            0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF
        ]
    )

    static let all: [TerminalTheme] = [.termiusDark, .tokyoNight, .dracula]

    static func byID(_ id: String) -> TerminalTheme {
        all.first { $0.id == id } ?? .termiusDark
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: alpha)
    }
}
