import SwiftUI

enum AppTheme {
    static let background = Color(red: 0.043, green: 0.055, blue: 0.078)       // #0B0E14
    static let surface = Color(red: 0.082, green: 0.098, blue: 0.137)          // #151923
    static let surfaceElevated = Color(red: 0.114, green: 0.137, blue: 0.192)  // #1D2331
    static let border = Color.white.opacity(0.08)

    static let accentGreen = Color(red: 0.063, green: 0.725, blue: 0.506)      // #10B981 Termius green
    static let accentBlue = Color(red: 0.231, green: 0.510, blue: 0.965)       // #3B82F6 Tailscale blue
    static let accentAmber = Color(red: 0.961, green: 0.620, blue: 0.043)      // #F59E0B
    static let accentRed = Color(red: 0.937, green: 0.267, blue: 0.267)        // #EF4444

    static let textPrimary = Color(red: 0.945, green: 0.961, blue: 0.976)      // #F1F5F9
    static let textSecondary = Color(red: 0.580, green: 0.639, blue: 0.722)    // #94A3B8
    static let textMuted = Color(red: 0.392, green: 0.455, blue: 0.545)        // #64748B
}

struct BadgePill: View {
    let text: String
    let icon: String?
    let tint: Color

    init(_ text: String, icon: String? = nil, tint: Color = AppTheme.accentGreen) {
        self.text = text
        self.icon = icon
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }
}
