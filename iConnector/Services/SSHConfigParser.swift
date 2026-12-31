import Foundation

struct ParsedSSHConfigHost: Identifiable, Hashable {
    let id = UUID()
    let alias: String
    let hostname: String
    let port: Int
    let username: String
    let keepAliveInterval: Int
}

enum SSHConfigParser {
    static func parse(_ content: String) -> [ParsedSSHConfigHost] {
        struct DraftHost {
            var alias: String
            var hostname: String?
            var port: Int?
            var username: String?
            var keepAliveInterval: Int?
        }

        var globalPort = 22
        var globalUser = "root"
        var globalKeepAlive = 30

        var drafts: [DraftHost] = []
        var activeIndices: [Int] = []
        var inGlobalWildcard = false

        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let parts = splitKeyValue(trimmed)
            guard let key = parts?.0.lowercased(), let value = parts?.1, !value.isEmpty else {
                continue
            }

            if key == "host" {
                let patterns = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                activeIndices.removeAll()
                inGlobalWildcard = patterns.contains("*")

                for pattern in patterns where !pattern.contains("*") && !pattern.contains("?") && !pattern.hasPrefix("!") {
                    drafts.append(DraftHost(alias: pattern))
                    activeIndices.append(drafts.count - 1)
                }
                continue
            }

            if inGlobalWildcard && activeIndices.isEmpty {
                switch key {
                case "port":
                    if let p = Int(value) { globalPort = p }
                case "user":
                    globalUser = value
                case "serveraliveinterval":
                    if let s = Int(value), s > 0 { globalKeepAlive = s }
                default:
                    break
                }
                continue
            }

            for index in activeIndices {
                switch key {
                case "hostname":
                    if drafts[index].hostname == nil { drafts[index].hostname = value }
                case "port":
                    if drafts[index].port == nil, let p = Int(value) { drafts[index].port = p }
                case "user":
                    if drafts[index].username == nil { drafts[index].username = value }
                case "serveraliveinterval":
                    if drafts[index].keepAliveInterval == nil, let s = Int(value), s > 0 {
                        drafts[index].keepAliveInterval = s
                    }
                default:
                    break
                }
            }
        }

        return drafts.map { draft in
            ParsedSSHConfigHost(
                alias: draft.alias,
                hostname: draft.hostname ?? draft.alias,
                port: draft.port ?? globalPort,
                username: draft.username ?? globalUser,
                keepAliveInterval: draft.keepAliveInterval ?? globalKeepAlive
            )
        }
    }

    private static func splitKeyValue(_ line: String) -> (String, String)? {
        if let eqIndex = line.firstIndex(of: "=") {
            let key = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eqIndex)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return (key, value)
        }

        guard let wsIndex = line.firstIndex(where: { $0.isWhitespace }) else { return nil }
        let key = String(line[..<wsIndex])
        let value = line[wsIndex...]
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return (key, value)
    }
}
