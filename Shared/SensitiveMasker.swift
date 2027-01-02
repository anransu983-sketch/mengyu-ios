import Foundation

/// 敏感信息脱敏器：统一服务于 MCP 服务端与后续 App 内 AI 助手。
/// 默认遮蔽：订阅 URL 路径与查询令牌、节点链接凭据、YAML/日志中的密码/UUID/密钥/Bearer 令牌。
enum SensitiveMasker {
    private static let keyValueRegex: NSRegularExpression? = {
        let pattern = #"(?i)(\b(?:password|passwd|pwd|uuid|secret|token|api[_-]?key|private[_-]?key|obfs-password|via-password|via|auth|psk|authorization)\b\s*[:=]\s*)(?:'[^']*'|\"[^\"]*\"|[^\s,;]+)"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let bearerRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)(Bearer\s+)[A-Za-z0-9._\-~+/=]{6,}"#)
    }()

    private static let proxyURIRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)\b(ss|ssr|vmess|vless|trojan|hysteria2?|tuic|anytls|tsubasa|socks5?)://[^\s\"'<>]+"#)
    }()

    private static let httpURLRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"https?://[^\s\"'<>]+"#)
    }()

    /// 对 URL 仅保留 scheme + host，路径与 query 全部脱敏（不泄露订阅 token）。
    static func maskURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed), let scheme = url.scheme, let host = url.host, !host.isEmpty {
            let portPart = url.port.map { ":\($0)" } ?? ""
            return "\(scheme)://\(host)\(portPart)/***(已脱敏)"
        }
        return "[已脱敏URL]"
    }

    /// 对自由文本（日志、诊断、配置片段）进行敏感凭据脱敏。
    static func maskText(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text

        if let regex = bearerRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "$1***")
        }

        if let regex = proxyURIRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "$1://***(已脱敏)")
        }

        if let regex = httpURLRegex {
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: out)
                for match in matches.reversed() {
                    let matched = ns.substring(with: match.range)
                    // 仅对含 query 参数或长路径的 URL 脱敏，保留短域名/纯 host 便于排错
                    if matched.contains("?") || matched.count > 36 {
                        mutable.replaceCharacters(in: match.range, with: maskURL(matched))
                    }
                }
                out = mutable as String
            }
        }

        if let regex = keyValueRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "$1***")
        }

        return out
    }

    /// 生成 UI 展示用的打码令牌（如 `my_mcp_••••a9f2`）。
    static func maskSecretForDisplay(_ secret: String) -> String {
        guard secret.count > 8 else { return String(repeating: "•", count: max(4, secret.count)) }
        let prefix = secret.prefix(6)
        let suffix = secret.suffix(4)
        return "\(prefix)••••••••\(suffix)"
    }
}
