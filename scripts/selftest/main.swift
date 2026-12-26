import Foundation

// 解析自测：占位数据，无真实节点/凭据。
// CI 在 macos runner 上 swiftc 编译 App/ConfigStore.swift + Shared/SharedState.swift + 本文件后运行。

var failures = 0

func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        print("PASS \(name)")
    } else {
        failures += 1
        print("FAIL \(name) \(detail)")
    }
}

func normalize(_ text: String) -> ConfigStore.Normalized? {
    try? ConfigStore.normalize(text)
}

// 1. Clash YAML 原样（含引号键、proxy-groups）
let yamlSample = """
'proxy-groups':
  - name: 代理
    type: select
    proxies: [DIRECT]
proxies:
  - name: 示例
    type: ss
    server: example.com
    port: 8388
    cipher: aes-128-gcm
    password: placeholder
rules:
  - MATCH,代理
"""
let yamlResult = normalize(yamlSample)
check("yaml原样", yamlResult?.yaml == yamlSample)

// 2. 多行折行 base64 + URL-safe + 无 padding
let linkList = """
ss://YWVzLTEyOC1nY206cGxhY2Vob2xkZXI@example.com:8388#示例SS
trojan://placeholder@example.com:443?sni=example.com#示例Trojan
"""
var encoded = Data(linkList.utf8).base64EncodedString()
encoded = encoded.replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
var folded = ""
var index = encoded.startIndex
while index < encoded.endIndex {
    let next = encoded.index(index, offsetBy: 16, limitedBy: encoded.endIndex) ?? encoded.endIndex
    folded += encoded[index..<next] + "\n"
    index = next
}
let base64Result = normalize(folded)
check("多行base64", base64Result?.nodeCount == 2, "nodeCount=\(base64Result?.nodeCount ?? -1)")
check("base64含ss", base64Result?.yaml.contains("type: ss") == true)

// 3. hy2 / tuic / anytls / socks5 / http 混合 + 不支持链接跳过 + 重名去重
let mixed = """
hysteria2://placeholder@example.com:443?sni=example.com&insecure=1&obfs=salamander&obfs-password=placeholder#同名
tuic://00000000-0000-0000-0000-000000000000:placeholder@example.com:443?sni=example.com&alpn=h3&congestion_control=bbr#同名
anytls://placeholder@example.com:443?sni=example.com&fp=chrome#示例AnyTLS
socks5://user:placeholder@example.com:1080#示例Socks
http://user:placeholder@example.com:8080#示例HTTP
ssr://placeholder
unknownproto://placeholder@example.com:1234#不支持
"""
let mixedResult = normalize(mixed)
check("混合节点数", mixedResult?.nodeCount == 5, "nodeCount=\(mixedResult?.nodeCount ?? -1)")
check("跳过计数", mixedResult?.skipped.count == 2, "skipped=\(mixedResult?.skipped ?? [])")
check("hy2类型", mixedResult?.yaml.contains("type: hysteria2") == true)
check("hy2 obfs", mixedResult?.yaml.contains("obfs-password: 'placeholder'") == true)
check("tuic类型", mixedResult?.yaml.contains("type: tuic") == true)
check("tuic拥塞", mixedResult?.yaml.contains("congestion-controller: bbr") == true)
check("anytls类型", mixedResult?.yaml.contains("type: anytls") == true)
check("socks5类型", mixedResult?.yaml.contains("type: socks5") == true)
check("http类型", mixedResult?.yaml.contains("type: http") == true)
check("重名去重", mixedResult?.yaml.contains("'同名 2'") == true)

// 4. vless reality + ws
let vless = "vless://00000000-0000-0000-0000-000000000000@example.com:443"
    + "?security=reality&sni=example.com&fp=chrome&pbk=placeholderkey&sid=ab12&flow=xtls-rprx-vision#示例VLESS"
let vlessResult = normalize(vless)
check("vless reality", vlessResult?.yaml.contains("public-key: placeholderkey") == true)
check("vless flow", vlessResult?.yaml.contains("flow: xtls-rprx-vision") == true)

// 5. Surge 风格文本应报错（不误认）
let surge = """
[Proxy]
示例 = ss, example.com, 8388, encrypt-method=aes-128-gcm, password=placeholder
[Rule]
FINAL,DIRECT
"""
check("Surge文本报错", normalize(surge) == nil)

// 6. HTML 应报错，诊断分类正确
let html = "<!DOCTYPE html><html><body>login</body></html>"
check("HTML报错", normalize(html) == nil)
check("诊断分类HTML", ConfigStore.classifyFirstLine(html) == "HTML页面")
check("诊断分类链接", ConfigStore.classifyFirstLine("ss://placeholder@example.com:8388#x") == "节点链接(ss)")

// 7. 全部不支持 → noUsableLinks
do {
    _ = try ConfigStore.normalize("ssr://placeholder\nunknownproto://x@example.com:1#y")
    check("全不支持报错", false)
} catch let error as ConfigStore.ImportError {
    if case .noUsableLinks(let skipped) = error {
        check("全不支持报错", skipped.count == 2)
    } else {
        check("全不支持报错", false, "\(error)")
    }
} catch {
    check("全不支持报错", false, "\(error)")
}

// 8. flag 重试 URL
let flagged = ConfigStore.urlAddingClashFlag(URL(string: "https://example.com/sub?token=placeholder")!)
check("flag追加", flagged?.absoluteString.contains("flag=clashmeta") == true)
let already = ConfigStore.urlAddingClashFlag(URL(string: "https://example.com/sub?flag=clash")!)
check("flag不重复", already == nil)

// 9. 响应预览脱敏
let preview = ConfigStore.sanitizedPreview(Data("error token=abcdefghijklmnopqrstuvwxyz0123456789".utf8))
check("预览脱敏", !preview.contains("abcdefghijklmnopqrstuvwxyz"), preview)

// 10. ATS / 网络错误中文化，不甩英文原文
let atsText = ConfigStore.friendlyErrorText(
    URLError(.appTransportSecurityRequiresSecureConnection))
check("ATS错误中文", atsText.contains("ATS") && !atsText.contains("App Transport"), atsText)
let timeoutText = ConfigStore.friendlyErrorText(URLError(.timedOut))
check("超时错误中文", timeoutText.contains("超时"), timeoutText)
let unknownText = ConfigStore.friendlyErrorText(
    NSError(domain: "ExampleDomain", code: 42, userInfo: nil))
check("未知错误只报码", unknownText.contains("42") && unknownText.contains("日志"), unknownText)

if failures > 0 {
    fatalError("自测失败 \(failures) 项")
}
print("全部自测通过")
