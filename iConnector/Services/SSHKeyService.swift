import Foundation
import Citadel
import Crypto

enum SSHKeyServiceError: LocalizedError {
    case emptyKey
    case unsupportedKeyFormat(String)
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyKey:
            return "私钥内容不能为空"
        case .unsupportedKeyFormat(let detail):
            return "暂不支持的私钥类型：\(detail)（当前支持 OpenSSH 格式的 Ed25519 / RSA 私钥）"
        case .parseFailed(let detail):
            return "私钥解析失败：\(detail)"
        }
    }
}

struct ParsedSSHKeyInfo {
    let keyType: String
    let normalizedPrivateKey: String
    let publicKeyOpenSSH: String
    let fingerprint: String
}

struct GeneratedEd25519Key {
    let privateKeyOpenSSH: String
    let publicKeyOpenSSH: String
    let fingerprint: String
}

enum SSHKeyService {
    static func normalizeKeyText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validateAndParse(privateKeyRaw: String, passphrase: String?) throws -> ParsedSSHKeyInfo {
        let normalized = normalizeKeyText(privateKeyRaw)
        guard !normalized.isEmpty else {
            throw SSHKeyServiceError.emptyKey
        }

        let detectedType: SSHKeyType
        do {
            detectedType = try SSHKeyDetection.detectPrivateKeyType(from: normalized)
        } catch {
            throw SSHKeyServiceError.parseFailed(error.localizedDescription)
        }

        let passphraseData = (passphrase?.isEmpty == false) ? passphrase?.data(using: .utf8) : nil

        switch detectedType {
        case .ed25519:
            do {
                let key = try Curve25519.Signing.PrivateKey(sshEd25519: normalized, decryptionKey: passphraseData)
                let (pubKey, fp) = makeEd25519PublicKeyAndFingerprint(publicKey: key.publicKey, comment: "")
                return ParsedSSHKeyInfo(
                    keyType: "ED25519",
                    normalizedPrivateKey: normalized,
                    publicKeyOpenSSH: pubKey,
                    fingerprint: fp
                )
            } catch {
                throw SSHKeyServiceError.parseFailed("Ed25519 私钥校验失败（若私钥有密码保护，请确认口令正确）：\(error.localizedDescription)")
            }

        case .rsa:
            do {
                _ = try Insecure.RSA.PrivateKey(sshRsa: normalized, decryptionKey: passphraseData)
                return ParsedSSHKeyInfo(
                    keyType: "RSA",
                    normalizedPrivateKey: normalized,
                    publicKeyOpenSSH: "",
                    fingerprint: "RSA OpenSSH Key"
                )
            } catch {
                throw SSHKeyServiceError.parseFailed("RSA 私钥校验失败（若私钥有密码保护，请确认口令正确）：\(error.localizedDescription)")
            }

        default:
            throw SSHKeyServiceError.unsupportedKeyFormat(detectedType.description)
        }
    }

    static func buildAuthenticationMethod(
        username: String,
        privateKeyRaw: String,
        passphrase: String?
    ) throws -> SSHAuthenticationMethod {
        let normalized = normalizeKeyText(privateKeyRaw)
        let detectedType = try SSHKeyDetection.detectPrivateKeyType(from: normalized)
        let passphraseData = (passphrase?.isEmpty == false) ? passphrase?.data(using: .utf8) : nil

        switch detectedType {
        case .ed25519:
            let key = try Curve25519.Signing.PrivateKey(sshEd25519: normalized, decryptionKey: passphraseData)
            return .ed25519(username: username, privateKey: key)
        case .rsa:
            let key = try Insecure.RSA.PrivateKey(sshRsa: normalized, decryptionKey: passphraseData)
            return .rsa(username: username, privateKey: key)
        default:
            throw SSHKeyServiceError.unsupportedKeyFormat(detectedType.description)
        }
    }

    static func generateEd25519Key(comment: String = "iConnector-iOS") -> GeneratedEd25519Key {
        let privateKey = Curve25519.Signing.PrivateKey()
        let pem = privateKey.makeSSHRepresentation(comment: comment)
        let (pub, fp) = makeEd25519PublicKeyAndFingerprint(publicKey: privateKey.publicKey, comment: comment)
        return GeneratedEd25519Key(
            privateKeyOpenSSH: pem,
            publicKeyOpenSSH: pub,
            fingerprint: fp
        )
    }

    private static func makeEd25519PublicKeyAndFingerprint(
        publicKey: Curve25519.Signing.PublicKey,
        comment: String
    ) -> (String, String) {
        let typeBytes = Array("ssh-ed25519".utf8)
        let rawBytes = Array(publicKey.rawRepresentation)

        var blob = Data()
        appendSSHString(typeBytes, to: &blob)
        appendSSHString(rawBytes, to: &blob)

        let base64Blob = blob.base64EncodedString()
        let publicLine = comment.isEmpty
            ? "ssh-ed25519 \(base64Blob)"
            : "ssh-ed25519 \(base64Blob) \(comment)"

        let digest = SHA256.hash(data: blob)
        let fpBase64 = Data(digest)
            .base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return (publicLine, "SHA256:\(fpBase64)")
    }

    private static func appendSSHString(_ bytes: [UInt8], to data: inout Data) {
        var length = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(contentsOf: bytes)
    }
}
