import Foundation

// MARK: - MITM 模块载荷编解码（主 App <-> 隧道扩展）
//
// providerConfiguration 总量上限 512KB。远程模块同一脚本被多个条目重复内嵌时
// 原始 JSON 可达 500KB+，再 base64 膨胀必超限。v2 载荷：
// 1. [Script Code] 段按内容去重，相同代码只存一份，模块文本里留引用标记；
// 2. 内层 JSON 整体 zlib 压缩后 base64。
// 隧道侧 decode 还原模块全文；解码失败返回 nil 并由调用方记日志（可见报错）。

enum ModulePayloadCodec {
    /// providerConfiguration 安全预算：系统上限 524288，留足余量。
    static let providerConfigBudget = 450_000
    private static let refPrefix = "@@MENGYU_SCRIPT_REF:"
    private static let refSuffix = "@@"

    struct Encoded {
        var payload: String
        /// 去重+压缩前原始载荷字节数（旧格式 JSON 大小）。
        var rawBytes: Int
        /// 实际下发字节数。
        var encodedBytes: Int
        /// 去重省下的脚本字节数。
        var dedupSavedBytes: Int
    }

    struct Decoded {
        var caCert: Data
        var caKey: Data
        var modules: [(id: String, text: String)]
    }

    static func encode(
        caCert: Data, caKey: Data, modules: [(id: String, text: String)]
    ) -> Encoded? {
        let caCertB64 = caCert.base64EncodedString()
        let caKeyB64 = caKey.base64EncodedString()
        // 不再额外构建整份未压缩 legacy JSON 翻倍内存，直接按明文尺寸估算原始字节数
        let rawBytes = caCertB64.utf8.count + caKeyB64.utf8.count
            + modules.reduce(64) { $0 + $1.id.utf8.count + $1.text.utf8.count + 32 }

        var uniqueScripts: [String] = []
        var scriptIndex: [String: Int] = [:]
        var dedupSaved = 0
        let dedupedModules: [[String: Any]] = modules.map { module in
            let text = dedupeScriptSections(module.text) { code in
                if let idx = scriptIndex[code] {
                    dedupSaved += code.utf8.count
                    return idx
                }
                let idx = uniqueScripts.count
                uniqueScripts.append(code)
                scriptIndex[code] = idx
                return idx
            }
            return ["id": module.id, "text": text]
        }

        let inner: [String: Any] = [
            "caCert": caCertB64,
            "caKey": caKeyB64,
            "scripts": uniqueScripts,
            "modules": dedupedModules,
        ]
        guard let innerData = try? JSONSerialization.data(withJSONObject: inner),
              let compressed = try? (innerData as NSData).compressed(using: .zlib)
        else { return nil }
        let outer: [String: Any] = [
            "v": 2,
            "codec": "zlib",
            "rawBytes": rawBytes,
            "data": (compressed as Data).base64EncodedString(),
        ]
        guard let outerData = try? JSONSerialization.data(withJSONObject: outer),
              let payload = String(data: outerData, encoding: .utf8)
        else { return nil }
        return Encoded(
            payload: payload, rawBytes: rawBytes,
            encodedBytes: payload.utf8.count, dedupSavedBytes: dedupSaved)
    }

    static func decode(_ payloadText: String) -> Decoded? {
        guard let data = payloadText.data(using: .utf8),
              let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        // v2 压缩格式
        if (outer["v"] as? NSNumber)?.intValue == 2,
           let b64 = outer["data"] as? String,
           let compressed = Data(base64Encoded: b64),
           let innerData = try? (compressed as NSData).decompressed(using: .zlib) as Data,
           let inner = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any],
           let caCertB64 = inner["caCert"] as? String,
           let caKeyB64 = inner["caKey"] as? String,
           let caCert = Data(base64Encoded: caCertB64),
           let caKey = Data(base64Encoded: caKeyB64),
           let moduleItems = inner["modules"] as? [[String: Any]] {
            let scripts = inner["scripts"] as? [String] ?? []
            let modules: [(id: String, text: String)] = moduleItems.compactMap { item in
                guard let id = item["id"] as? String,
                      let text = item["text"] as? String else { return nil }
                return (id, restoreScriptSections(text, scripts: scripts))
            }
            guard !modules.isEmpty else { return nil }
            return Decoded(caCert: caCert, caKey: caKey, modules: modules)
        }
        // 旧格式兼容（未压缩 JSON）
        if let caCertB64 = outer["caCert"] as? String,
           let caKeyB64 = outer["caKey"] as? String,
           let caCert = Data(base64Encoded: caCertB64),
           let caKey = Data(base64Encoded: caKeyB64),
           let moduleItems = outer["modules"] as? [[String: Any]] {
            let modules: [(id: String, text: String)] = moduleItems.compactMap { item in
                guard let id = item["id"] as? String,
                      let text = item["text"] as? String else { return nil }
                return (id, text)
            }
            guard !modules.isEmpty else { return nil }
            return Decoded(caCert: caCert, caKey: caKey, modules: modules)
        }
        return nil
    }

    /// 超限兜底判定：配置 YAML 永远保留，载荷放不下就丢载荷保连接。
    static func shouldIncludePayload(configBytes: Int, payloadBytes: Int) -> Bool {
        configBytes + payloadBytes + 4096 <= providerConfigBudget
    }

    // MARK: [Script Code] 段去重/还原（与 ModuleEngine.parse 同一分段规则）

    private static func dedupeScriptSections(
        _ text: String, indexForCode: (String) -> Int
    ) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var out: [String] = []
        var codeLines: [String]? = nil
        func flush() {
            guard let lines = codeLines else { return }
            let code = lines.joined(separator: "\n")
            out.append("\(refPrefix)\(indexForCode(code))\(refSuffix)")
            codeLines = nil
        }
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isSection = ModuleEngine.isModuleSectionHeader(trimmed)
            if codeLines != nil {
                if isSection {
                    flush()
                } else {
                    codeLines?.append(line)
                    continue
                }
            }
            out.append(line)
            if isSection,
               trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                   .lowercased().hasPrefix("script code ") {
                codeLines = []
            }
        }
        flush()
        return out.joined(separator: "\n")
    }

    private static func restoreScriptSections(_ text: String, scripts: [String]) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map { rawLine in
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(refPrefix), trimmed.hasSuffix(refSuffix),
               let idx = Int(trimmed.dropFirst(refPrefix.count).dropLast(refSuffix.count)),
               scripts.indices.contains(idx) {
                return scripts[idx]
            }
            return line
        }.joined(separator: "\n")
    }
}
