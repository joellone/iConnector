import Foundation
import SwiftData

@Model
final class SSHKeyItem {
    var id: UUID
    var name: String
    var keyType: String
    var publicKeyOpenSSH: String
    var fingerprint: String
    var hasPassphrase: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        keyType: String,
        publicKeyOpenSSH: String = "",
        fingerprint: String = "",
        hasPassphrase: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.keyType = keyType
        self.publicKeyOpenSSH = publicKeyOpenSSH
        self.fingerprint = fingerprint
        self.hasPassphrase = hasPassphrase
        self.createdAt = createdAt
    }
}
