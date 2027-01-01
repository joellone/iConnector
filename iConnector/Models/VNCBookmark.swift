import Foundation
import SwiftData

@Model
final class VNCBookmark {
    var id: UUID
    var name: String
    var host: String
    var port: Int
    /// 指定偏好的 SSH 跳板主机 ID；nil 表示自动（优先复用当前已连上的 SSH 会话，否则走内置 Tailscale）
    var preferredJumpHostID: UUID?
    var viewOnly: Bool
    var lastConnectedAt: Date?
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int = 5900,
        preferredJumpHostID: UUID? = nil,
        viewOnly: Bool = false,
        lastConnectedAt: Date? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.preferredJumpHostID = preferredJumpHostID
        self.viewOnly = viewOnly
        self.lastConnectedAt = lastConnectedAt
        self.createdAt = createdAt
    }

    var addressDisplay: String {
        "\(host):\(port)"
    }
}
