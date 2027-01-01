import Foundation
import Security

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "钥匙串存取失败 (OSStatus: \(status))"
        case .invalidData:
            return "钥匙串数据格式无效"
        }
    }
}

final class KeychainService: Sendable {
    static let shared = KeychainService()
    private let service = "com.joellone.iConnector"

    private init() {}

    func saveSecret(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    func loadSecret(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func deleteSecret(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Typed Account Helpers

    func saveHostPassword(_ password: String, hostID: UUID) throws {
        try saveSecret(password, account: "host.password.\(hostID.uuidString)")
    }

    func loadHostPassword(hostID: UUID) -> String? {
        loadSecret(account: "host.password.\(hostID.uuidString)")
    }

    func deleteHostPassword(hostID: UUID) {
        deleteSecret(account: "host.password.\(hostID.uuidString)")
    }

    func savePrivateKey(_ pem: String, keyID: UUID) throws {
        try saveSecret(pem, account: "sshkey.private.\(keyID.uuidString)")
    }

    func loadPrivateKey(keyID: UUID) -> String? {
        loadSecret(account: "sshkey.private.\(keyID.uuidString)")
    }

    func saveKeyPassphrase(_ passphrase: String, keyID: UUID) throws {
        if passphrase.isEmpty {
            deleteSecret(account: "sshkey.passphrase.\(keyID.uuidString)")
        } else {
            try saveSecret(passphrase, account: "sshkey.passphrase.\(keyID.uuidString)")
        }
    }

    func loadKeyPassphrase(keyID: UUID) -> String? {
        loadSecret(account: "sshkey.passphrase.\(keyID.uuidString)")
    }

    func deleteKeySecrets(keyID: UUID) {
        deleteSecret(account: "sshkey.private.\(keyID.uuidString)")
        deleteSecret(account: "sshkey.passphrase.\(keyID.uuidString)")
    }

    func saveVNCPassword(_ password: String, bookmarkID: UUID) throws {
        if password.isEmpty {
            deleteSecret(account: "vnc.password.\(bookmarkID.uuidString)")
        } else {
            try saveSecret(password, account: "vnc.password.\(bookmarkID.uuidString)")
        }
    }

    func loadVNCPassword(bookmarkID: UUID) -> String? {
        loadSecret(account: "vnc.password.\(bookmarkID.uuidString)")
    }

    func deleteVNCPassword(bookmarkID: UUID) {
        deleteSecret(account: "vnc.password.\(bookmarkID.uuidString)")
    }
}
