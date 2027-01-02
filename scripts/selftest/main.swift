import CryptoKit
import Darwin
import Foundation

// 解析自测：占位数据，无真实节点/凭据。
// CI 在 macos runner 上 swiftc 编译 App/ConfigStore.swift + Shared/SharedState.swift + 本文件后运行。

var failures = 0

func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    let line = condition ? "PASS \(name)" : "FAIL \(name) \(detail)"
    FileHandle.standardError.write(Data((line + "\n").utf8))
    if !condition { failures += 1 }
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


// 11. ConfigInspect：YAML 节点计数 / sing-box JSON 拦截 / 预检
let inspectYAML = ConfigInspect.inspect(yamlSample)
check("inspect yaml格式", inspectYAML.format == .clashYAML, inspectYAML.summary)
check("inspect yaml节点数", inspectYAML.proxyCount == 1, inspectYAML.summary)
check("inspect yaml组数", inspectYAML.groupCount == 1, inspectYAML.summary)
check("inspect yaml可连", inspectYAML.connectBlocker == nil)
check("normalize yaml计数", yamlResult?.nodeCount == 1,
      "nodeCount=\(yamlResult?.nodeCount ?? -1)")

let multiYAML = """
proxies:
  - name: 甲
    type: ss
    server: example.com
    port: 8388
  - {name: 乙, type: trojan, server: example.com, port: 443}
proxy-providers:
  provider-a:
    type: http
    url: https://example.com/sub
  provider-b:
    type: http
    url: https://example.com/sub2
rules:
  - MATCH,DIRECT
"""
let multiReport = ConfigInspect.inspect(multiYAML)
check("inspect 多节点", multiReport.proxyCount == 2, multiReport.summary)
check("inspect providers", multiReport.providerCount == 2, multiReport.summary)

let emptyYAML = "proxies: []\nrules:\n  - MATCH,DIRECT\n"
let emptyReport = ConfigInspect.inspect(emptyYAML)
check("inspect 空proxies", emptyReport.proxyCount == 0, emptyReport.summary)
check("inspect 空proxies拦截", emptyReport.connectBlocker != nil)

let singbox = """
{"outbounds":[{"type":"shadowsocks","tag":"示例","server":"example.com","server_port":8388},
{"type":"direct","tag":"direct"}],"route":{"final":"示例"}}
"""
let singboxReport = ConfigInspect.inspect(singbox)
check("inspect singbox", singboxReport.format == .singboxJSON, singboxReport.summary)
check("inspect singbox节点", singboxReport.proxyCount == 1, singboxReport.summary)
check("inspect singbox拦截", singboxReport.connectBlocker?.contains("sing-box") == true)
check("normalize singbox报错", normalize(singbox) == nil)

let clashJSON = "{\"proxies\":[{\"name\":\"示例\",\"type\":\"ss\"}]}"
let clashJSONReport = ConfigInspect.inspect(clashJSON)
check("inspect clash-json", clashJSONReport.format == .clashYAML
      && clashJSONReport.proxyCount == 1, clashJSONReport.summary)

let linkReport = ConfigInspect.inspect(linkList)
check("inspect 链接列表", linkReport.format == .linkList && linkReport.proxyCount == 2,
      linkReport.summary)
check("inspect html", ConfigInspect.inspect(html).format == .html)
check("inspect base64", ConfigInspect.inspect(folded).format == .base64)

// 12. ConfigInjector：未预置 GeoData 时清理 GEOIP(非LAN)/GEOSITE/IP-ASN 与 DNS geosite/geoip
let geoYAML = """
geodata-mode: true
dns:
  enable: true
  fallback-filter:
    geoip: true
    geoip-code: CN
    geosite:
      - gfw
  fake-ip-filter:
    - '*.lan'
    - 'geosite:cn'
proxies:
  - name: 示例
    type: ss
    server: example.com
    port: 8388
    cipher: aes-128-gcm
    password: placeholder
rules:
  - DOMAIN-SUFFIX,google.com,示例
  - GEOIP,LAN,DIRECT,no-resolve
  - GEOIP,CN,DIRECT
  - GEOSITE,cn,DIRECT
  - IP-ASN,13335,DIRECT
  - MATCH,示例
"""
let injectedNoGeo = ConfigInjector.inject(userYAML: geoYAML, loopbackEnabled: false, geodata: .none)
check("保留GEOIP LAN", injectedNoGeo.contains("GEOIP,LAN,DIRECT,no-resolve"))
check("剔除GEOIP CN", !injectedNoGeo.contains("GEOIP,CN,DIRECT"))
check("剔除GEOSITE", !injectedNoGeo.contains("GEOSITE,cn,DIRECT"))
check("剔除IP-ASN", !injectedNoGeo.contains("IP-ASN,13335,DIRECT"))
check("关闭fallback geoip", injectedNoGeo.contains("geoip: false") && !injectedNoGeo.contains("geoip: true"))
check("剔除fake-ip geosite", !injectedNoGeo.contains("geosite:cn") && injectedNoGeo.contains("*.lan"))
check("保留MATCH规则", injectedNoGeo.contains("MATCH,示例"))
let injectedWithGeo = ConfigInjector.inject(userYAML: geoYAML, loopbackEnabled: false, geodata: .all)
check("有geodata时保留GEOIP CN", injectedWithGeo.contains("GEOIP,CN,DIRECT"))

// 13. ProfileRepository：迁移旧配置、多份保存/重名去重、编辑更新、切换、删除
do {
    let testDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mengyu-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: testDir) }
    let repo = ProfileRepository(directory: testDir)
    let migrated = repo.migrateLegacyIfNeeded(legacyYAML: yamlSample, legacyName: "旧配置")
    check("旧配置迁移", migrated.profiles.count == 1 && migrated.profiles[0].name == "旧配置")
    check("旧配置自动激活", migrated.activeID == migrated.profiles[0].id)

    let (added, afterAdd) = try! repo.addProfile(
        name: "旧配置", yaml: multiYAML, sourceURL: "https://example.com/sub", activate: true)
    check("重名自动编号", added.name == "旧配置 2", added.name)
    check("多份并存", afterAdd.profiles.count == 2 && afterAdd.activeID == added.id)
    check("节点计数写入元数据", added.nodeCount == 2 && added.sourceHost == "example.com")

    let (edited, afterEdit) = try! repo.updateProfile(
        id: added.id, name: "自建主力", yaml: yamlSample, sourceURL: nil)
    check("编辑更新名称与正文", edited.name == "自建主力" && edited.nodeCount == 1 && edited.sourceURL == nil)
    check("编辑后读回一致", repo.readYAML(for: edited) == yamlSample && afterEdit.profiles.count == 2)

    let firstID = migrated.profiles[0].id
    let (switched, afterSwitch) = try! repo.selectProfile(id: firstID)
    check("切换配置", switched.id == firstID && afterSwitch.activeID == firstID)

    let afterDelete = try! repo.deleteProfile(id: firstID)
    check("删除当前配置自动回退", afterDelete.profiles.count == 1 && afterDelete.activeID == added.id)
}

// 14. LocalIPCServer：只监听 127.0.0.1、强制 Bearer 鉴权、返回状态与日志快照
do {
    let secret = "selftest-ipc-token-0110"
    let server = LocalIPCServer(port: 0, secret: secret) {
        LocalIPCServer.Snapshot(
            status: "running",
            coreVersion: "v1.19.35-clash.2",
            log: "[tunnel] selftest ok"
        )
    }
    try! server.start()
    defer { server.stop() }
    check("LocalIPC绑定端口", server.boundPort > 0, "port=\(server.boundPort)")

    func syncGet(path: String, auth: String?) -> (Int, Data) {
        let url = URL(string: "http://127.0.0.1:\(server.boundPort)\(path)")!
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        if let auth { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        let sem = DispatchSemaphore(value: 0)
        var statusCode = -1
        var body = Data()
        session.dataTask(with: req) { data, resp, _ in
            statusCode = (resp as? HTTPURLResponse)?.statusCode ?? -1
            body = data ?? Data()
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 4)
        session.invalidateAndCancel()
        return (statusCode, body)
    }

    let (noAuthCode, _) = syncGet(path: "/status", auth: nil)
    check("LocalIPC无令牌拒绝", noAuthCode == 403, "code=\(noAuthCode)")

    let (badAuthCode, _) = syncGet(path: "/status", auth: "Bearer wrong-token")
    check("LocalIPC错令牌拒绝", badAuthCode == 403, "code=\(badAuthCode)")

    let (okCode, okBody) = syncGet(path: "/status", auth: "Bearer \(secret)")
    let json = (try? JSONSerialization.jsonObject(with: okBody)) as? [String: String]
    check("LocalIPC鉴权通过", okCode == 200, "code=\(okCode)")
    check("LocalIPC返回快照",
          json?["status"] == "running"
          && json?["coreVersion"] == "v1.19.35-clash.2"
          && json?["log"] == "[tunnel] selftest ok"
          && json?["channel"] == "loopback-ipc",
          "\(json ?? [:])")
}

// 15. ConfigInjector：注入本地回环 external-controller 与 secret，覆盖用户原值
do {
    let withUserCtrl = """
    external-controller: 0.0.0.0:9090
    secret: old-unsafe
    proxies:
      - name: 示例
        type: ss
        server: example.com
        port: 8388
    rules:
      - MATCH,DIRECT
    """
    let injected = ConfigInjector.inject(
        userYAML: withUserCtrl,
        loopbackEnabled: false,
        geodata: .none,
        controllerAddress: "127.0.0.1:3092",
        controllerSecret: "session-secret-020"
    )
    check("注入回环控制器", injected.contains("external-controller: 127.0.0.1:3092"))
    check("注入会话secret", injected.contains("secret: 'session-secret-020'"))
    check("覆盖原external-controller", !injected.contains("0.0.0.0:9090") && !injected.contains("old-unsafe"))
}

// 16. ClashAPIClient：路径编码、流量/内存/策略组/规则/命中/规则匹配/连接/DNS 解码
do {
    let encoded = ClashAPIClient.percentEncodePathSegment("🚀 节点/香港?a#b")
    check("中文Emoji路径编码", !encoded.contains("/") && !encoded.contains("?") && !encoded.contains("#") && encoded.contains("%2F"), encoded)

    let trafficJSON = Data(#"{"up":2048,"down":1048576,"upTotal":4096,"downTotal":2097152,"rateFresh":1}"#.utf8)
    let t = try! ClashAPIClient.decodeTraffic(trafficJSON)
    check("解码traffic", t.up == 2048 && t.down == 1_048_576 && t.rateFresh)
    check("格式化流量", ClashAPIClient.formatBytes(1_048_576) == "1.0 MB" && ClashAPIClient.formatSpeed(2048) == "2.0 KB/s")

    let memJSON = Data(#"{"inuse":10485760,"oslimit":52428800,"footprint":24117248}"#.utf8)
    let m = try! ClashAPIClient.decodeMemory(memJSON)
    check("解码memory优先footprint", m.displayBytes == 24_117_248)

    let proxiesJSON = Data(#"""
    {
      "proxies": {
        "GLOBAL": {"name":"GLOBAL","type":"Selector","now":"节点选择","all":["节点选择","自动测速","香港 01","DIRECT"],"alive":true,"udp":true},
        "自动测速": {"name":"自动测速","type":"URLTest","now":"香港 01","all":["香港 01"],"alive":true,"udp":true},
        "节点选择": {"name":"节点选择","type":"Selector","now":"香港 01","all":["自动测速","香港 01","DIRECT"],"alive":true,"udp":true},
        "香港 01": {"name":"香港 01","type":"VLESS","alive":true,"udp":true,"history":[{"delay":88}]}
      }
    }
    """#.utf8)
    let ps = try! ClashAPIClient.decodeProxies(proxiesJSON)
    check("策略组按GLOBAL顺序", ps.groups.map(\.name) == ["节点选择", "自动测速", "GLOBAL"], "\(ps.groups.map(\.name))")
    check("节点延迟提取", ps.nodesByName["香港 01"]?.latestDelay == 88)

    let ruleHitsJSON = Data(#"{"total":12,"noted":1,"rules":[{"index":3,"type":"DOMAIN-SUFFIX","payload":"google.com","proxy":"节点选择","extra":{"hitCount":9,"disabled":false}}]}"#.utf8)
    let rh = try! ClashAPIClient.decodeRuleHits(ruleHitsJSON)
    check("解码规则命中", rh.total == 12 && rh.rules.count == 1 && rh.rules[0].hitCount == 9)

    let matchJSON = Data(#"{"mode":"rule","host":"google.com","decided":true,"rule":{"index":3,"type":"DOMAIN-SUFFIX","payload":"google.com"},"proxy":"节点选择","chain":["香港 01","节点选择"],"notes":[]}"#.utf8)
    let mr = try! ClashAPIClient.decodeRuleMatch(matchJSON)
    check("解码规则诊断", mr.rule?.type == "DOMAIN-SUFFIX" && mr.proxy == "节点选择" && mr.chain.count == 2)

    let connsJSON = Data(#"{"downloadTotal":500,"uploadTotal":200,"connections":[{"id":"c1","metadata":{"host":"github.com","destinationPort":"443","network":"tcp"},"upload":100,"download":400,"rule":"DOMAIN-SUFFIX","rulePayload":"github.com","chains":["香港 01","节点选择"]}]}"#.utf8)
    let cs = try! ClashAPIClient.decodeConnections(connsJSON)
    check("解码活跃连接", cs.connections.count == 1 && cs.connections[0].endpointText == "github.com:443" && cs.connections[0].primaryOutbound == "香港 01")

    let dnsExpJSON = Data(#"{"domain":"apple.com","type":"A","source":"nameserver","answeredBy":"223.5.5.5:53","candidates":["223.5.5.5:53"],"answer":["17.253.144.10"],"probed":true,"cache":{"hit":true,"expiresAt":"2026-12-31T20:00:00Z","stale":false}}"#.utf8)
    let de = try! ClashAPIClient.decodeDNSExplain(dnsExpJSON)
    check("解码DNS诊断", de.answeredBy == "223.5.5.5:53" && de.answer == ["17.253.144.10"] && de.cacheHit == true)
}

// 17. SensitiveMasker：遮蔽订阅 URL 令牌、节点链接、Bearer 令牌与密码字段
do {
    let maskedURL = SensitiveMasker.maskURL("https://sub.example.com/api/v1/client?token=secret123456")
    check("订阅URL脱敏保留域名", maskedURL.contains("https://sub.example.com/") && !maskedURL.contains("secret123456"), maskedURL)

    let rawLog = "Authorization: Bearer my_secret_token_999 password=myPass123 vless://uuid-123@node.example.com:443#HK"
    let masked = SensitiveMasker.maskText(rawLog)
    check("Bearer脱敏", !masked.contains("my_secret_token_999"), masked)
    check("密码字段脱敏", !masked.contains("myPass123"), masked)
    check("节点URI脱敏", !masked.contains("uuid-123") && masked.contains("vless://***"), masked)

    let displayMask = SensitiveMasker.maskSecretForDisplay("my_mcp_1234567890abcdef")
    check("令牌打码展示", displayMask.hasPrefix("my_mcp") && displayMask.hasSuffix("cdef") && !displayMask.contains("1234567890"), displayMask)
}

// 18. OpenAIClient：Base URL 规范化、/models 解码、chat/completions 含 tools 编解码
do {
    check("BaseURL自动补v1", OpenAIClient.normalizedBaseURL("https://api.openai.com/")?.absoluteString == "https://api.openai.com/v1")
    check("BaseURL保留已有路径", OpenAIClient.normalizedBaseURL("https://openrouter.ai/api/v1/")?.absoluteString == "https://openrouter.ai/api/v1")

    let modelsJSON = Data(#"{"data":[{"id":"gpt-4o"},{"id":"deepseek-chat"},{"id":"gpt-4o"}]}"#.utf8)
    let models = try! OpenAIClient.decodeModelList(modelsJSON)
    check("拉模型列表去重排序", models == ["deepseek-chat", "gpt-4o"], "\(models)")

    let toolDesc = AgentToolRegistry.allDefinitions.first!.openAIDescriptor()
    let reqBody = try! OpenAIClient.buildChatRequestBody(
        model: "gpt-4o-mini",
        messages: [OpenAIChatMessage(role: .user, content: "检查状态")],
        tools: [toolDesc]
    )
    let reqObj = try! JSONSerialization.jsonObject(with: reqBody) as! [String: Any]
    check("OpenAI请求含tools", (reqObj["tools"] as? [[String: Any]])?.count == 1 && (reqObj["model"] as? String) == "gpt-4o-mini")

    let replyJSON = Data(#"""
    {
      "choices": [{
        "finish_reason": "tool_calls",
        "message": {
          "role": "assistant",
          "content": null,
          "tool_calls": [{
            "id": "call_abc",
            "type": "function",
            "function": {"name": "match_rule", "arguments": "{\"host\":\"google.com\",\"port\":443}"}
          }]
        }
      }]
    }
    """#.utf8)
    let reply = try! OpenAIClient.decodeChatReply(replyJSON)
    check("OpenAI解码tool_calls", reply.toolCalls.count == 1 && reply.toolCalls[0].name == "match_rule")
    check("OpenAI解析tool参数", (reply.toolCalls[0].parsedArguments()["host"] as? String) == "google.com")
}

// 19. 端到端 MCPServer + AgentToolRegistry + 权限控制 + 敏感脱敏 + 受控写提案/确认/回滚 + 审计日志
do {
    final class MockToolDataSource: AgentToolDataSource, @unchecked Sendable {
        private let lock = NSLock()
        private var currentYAML = """
        proxies:
          - name: 节点A
            type: ss
            server: example.com
            port: 8388
            cipher: aes-128-gcm
            password: super_secret_node_pwd
        proxy-groups:
          - name: Proxy
            type: select
            proxies:
              - 节点A
              - DIRECT
        rules:
          - MATCH,Proxy
        """
        private var currentMode: ProxyMode = .rule
        private var selectedNode = "节点A"

        func getYAML() -> String { lock.lock(); defer { lock.unlock() }; return currentYAML }
        func getMode() -> ProxyMode { lock.lock(); defer { lock.unlock() }; return currentMode }
        func getSelectedNode() -> String { lock.lock(); defer { lock.unlock() }; return selectedNode }

        func runtimeStatus() async -> ToolRuntimeStatusSnapshot {
            ToolRuntimeStatusSnapshot(
                vpnStatus: "connected(已连接)", isConnected: true, connectedSeconds: 120,
                coreVersion: "v1.19.35-clash.2", activeProfileName: "测试主力",
                activeProfileNodeCount: 1, activeProfileGroupCount: 1,
                loopbackEnabled: false, controllerPort: 3092
            )
        }
        func profileSummaries() async -> [ToolProfileSummary] {
            [
                ToolProfileSummary(
                    id: "p1", name: "测试主力", isActive: true, nodeCount: 1, groupCount: 1,
                    byteCount: getYAML().utf8.count, sourceHost: "sub.example.com",
                    sourceURL: "https://sub.example.com/sub?token=super_secret_sub_token",
                    updatedAtISO: "2026-12-31T19:00:00Z"
                )
            ]
        }
        func activeProfileDetail() async -> ActiveProfileDetail? {
            ActiveProfileDetail(id: "p1", name: "测试主力", yaml: getYAML())
        }
        func fetchMode() async throws -> ProxyMode { getMode() }
        func fetchTraffic() async throws -> TrafficSnapshot {
            TrafficSnapshot(up: 100, down: 200, upTotal: 1000, downTotal: 2000, rateFresh: true)
        }
        func fetchMemory() async throws -> MemorySnapshot {
            MemorySnapshot(inuse: 10_000_000, oslimit: 50_000_000, footprint: 20_000_000)
        }
        func fetchConnections() async throws -> ConnectionsSnapshot {
            ConnectionsSnapshot(downloadTotal: 2000, uploadTotal: 1000, connections: [])
        }
        func fetchProxies() async throws -> ProxiesSnapshot {
            ProxiesSnapshot(
                groups: [
                    ProxyGroupInfo(name: "Proxy", type: "Selector", now: getSelectedNode(), all: ["节点A", "DIRECT"], udp: true, alive: true)
                ],
                nodesByName: [
                    "节点A": ProxyNodeInfo(name: "节点A", type: "Shadowsocks", alive: true, udp: true, latestDelay: 75)
                ]
            )
        }
        func testNodeDelay(name: String, timeoutMs: Int) async throws -> Int { 75 }
        func fetchRuleHits(limit: Int) async throws -> RuleHitsPage {
            RuleHitsPage(total: 10, noted: 0, rules: [])
        }
        func fetchRules() async throws -> [RuleItem] { [] }
        func matchRule(host: String, port: Int) async throws -> RuleMatchResult {
            RuleMatchResult(mode: "rule", host: host, resolvedIP: "", fakeIP: false, decided: true,
                            rule: RuleMatchRuleDetail(index: 0, type: "MATCH", payload: ""),
                            proxy: "DIRECT", chain: ["DIRECT"], notes: [], error: nil)
        }
        func explainDNS(domain: String, type: String) async throws -> DNSExplainResult {
            DNSExplainResult(domain: domain, type: type, source: "nameserver", matchedRule: "",
                             candidates: ["223.5.5.5:53"], answeredBy: "223.5.5.5:53",
                             answer: ["1.2.3.4"], probed: true, cacheHit: false, cacheExpiresAt: nil, cacheStale: nil)
        }
        func queryDNS(domain: String, type: String) async throws -> DNSQueryResult {
            DNSQueryResult(status: 0, answers: [])
        }
        func readLogs(source: String, maxLines: Int) async -> (appLog: String, tunnelLog: String) {
            ("app ok password=topsecret", "tunnel ok")
        }
        func moduleSummaries() async -> [[String: Any]] { [] }
        func saveModule(id: String, text: String, enable: Bool) async -> [String: Any] {
            ["id": id, "enabled": enable]
        }
        func setModuleEnabled(id: String, enabled: Bool) async -> [String: Any] {
            ["id": id, "exists": true, "enabled": enabled]
        }
        func applySetMode(_ mode: ProxyMode) async throws {
            lock.lock(); currentMode = mode; lock.unlock()
        }
        func applySelectProxy(group: String, node: String) async throws {
            lock.lock(); selectedNode = node; lock.unlock()
        }
        func applyUpdatedConfig(profileID: String, newName: String, newYAML: String, reconnectIfConnected: Bool) async throws {
            lock.lock(); currentYAML = newYAML; lock.unlock()
        }
        func applySwitchProfile(profileID: String) async throws {}
        func applyImportSubscription(url: String, name: String) async throws -> String { "已导入" }
        func applyUpdateSubscription(profileID: String) async throws -> String { "已更新" }
        func applyUpdateRemoteModule(id: String) async throws -> String { "已更新" }
        func applySetMITMEnabled(_ enabled: Bool) async {}
        func applySetLoopbackEnabled(_ enabled: Bool) async {}
        func applySetVPNConnected(_ connected: Bool) async throws {}
        func applyUpsertSkill(_ skill: AgentSkill) async {}
        func applyDeleteSkill(id: String) async throws {}
        func applyInvalidateLedger(query: String, evidence: String) async -> Int { 0 }
        func ledgerMatchCount(query: String) async -> Int { 0 }
    }

    final class PolicyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ToolAccessPolicy()
        func get() -> ToolAccessPolicy {
            lock.lock(); defer { lock.unlock() }; return value
        }
        func disable(_ scope: ToolPermissionScope) {
            lock.lock(); value.enabledScopes.remove(scope); lock.unlock()
        }
    }

    let snapDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mengyu-snaptest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: snapDir) }

    let mockDS = MockToolDataSource()
    let policyBox = PolicyBox()
    let audit = ToolActivityLog()
    let proposalStore = WriteProposalStore()
    let snapStore = ConfigSnapshotStore(directory: snapDir)
    let registry = AgentToolRegistry(
        dataSource: mockDS,
        policyProvider: { policyBox.get() },
        activityLog: audit,
        proposalStore: proposalStore,
        snapshotStore: snapStore
    )
    let mcpToken = "my_mcp_selftest_token_040"
    let mcpServer = MCPServer(
        port: 0,
        bindScope: .loopbackOnly,
        tokenProvider: { mcpToken },
        registry: registry
    )
    try! mcpServer.start()
    defer { mcpServer.stop() }
    check("MCP绑定端口", mcpServer.boundPort > 0, "port=\(mcpServer.boundPort)")

    func mcpPost(_ bodyObj: [String: Any], auth: String?) -> (Int, [String: Any]?) {
        let url = URL(string: "http://127.0.0.1:\(mcpServer.boundPort)/mcp")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.httpBody = try! JSONSerialization.data(withJSONObject: bodyObj)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        let sem = DispatchSemaphore(value: 0)
        var code = -1
        var parsed: [String: Any]?
        session.dataTask(with: req) { data, resp, _ in
            code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if let data { parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 6)
        session.invalidateAndCancel()
        return (code, parsed)
    }

    let (unauthCode, _) = mcpPost(["jsonrpc": "2.0", "id": 1, "method": "initialize"], auth: nil)
    check("MCP无令牌401拒绝", unauthCode == 401, "code=\(unauthCode)")

    let (initCode, initBody) = mcpPost(["jsonrpc": "2.0", "id": 1, "method": "initialize"], auth: "Bearer \(mcpToken)")
    let initRes = initBody?["result"] as? [String: Any]
    check("MCP初始化成功", initCode == 200 && (initRes?["protocolVersion"] as? String) == MCPServer.protocolVersion)

    let (listCode, listBody) = mcpPost(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], auth: "Bearer \(mcpToken)")
    let tools = ((listBody?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
    let mcpVisible = AgentToolRegistry.allDefinitions.filter {
        ToolAccessPolicy().allows($0.scope, caller: .mcp) }.count
    check("MCP工具暴露=默认开放域", listCode == 200 && tools.count == mcpVisible,
          "count=\(tools.count) visible=\(mcpVisible) all=\(AgentToolRegistry.allDefinitions.count)")
    check("MCP新受控写默认关",
          !ToolAccessPolicy().allows(.writeProfile, caller: .mcp)
          && !ToolAccessPolicy().allows(.writeModules, caller: .mcp)
          && !ToolAccessPolicy().allows(.writeSwitches, caller: .mcp)
          && !ToolAccessPolicy().allows(.writeConnection, caller: .mcp)
          && !ToolAccessPolicy().allows(.writeSkillMemory, caller: .mcp)
          && ToolAccessPolicy().allows(.writeModules, caller: .aiAssistant)
          && ToolAccessPolicy().allows(.writeConfig, caller: .mcp))

    let (callCode, callBody) = mcpPost([
        "jsonrpc": "2.0", "id": 3, "method": "tools/call",
        "params": ["name": "get_profiles_summary", "arguments": [:]],
    ], auth: "Bearer \(mcpToken)")
    let callResult = callBody?["result"] as? [String: Any]
    let firstText = ((callResult?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    check("MCP调用成功且订阅令牌已脱敏",
          callCode == 200 && (callResult?["isError"] as? Bool) == false
          && firstText.contains("sub.example.com") && !firstText.contains("super_secret_sub_token"),
          firstText)

    // 受控写：通过 MCP 提交加规则提案，未确认前绝不修改配置；确认后自动留快照并生效，再回滚恢复原状
    let (_, proposeBody) = mcpPost([
        "jsonrpc": "2.0", "id": 10, "method": "tools/call",
        "params": ["name": "propose_add_rules", "arguments": ["rules": ["DOMAIN-SUFFIX,icloud.com,DIRECT"]]],
    ], auth: "Bearer \(mcpToken)")
    let propResult = proposeBody?["result"] as? [String: Any]
    let propText = ((propResult?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    let propJSON = (try? JSONSerialization.jsonObject(with: Data(propText.utf8))) as? [String: Any]
    let propID = propJSON?["proposalId"] as? String ?? ""
    check("受控写仅生成待确认提案不直写",
          (propJSON?["status"] as? String) == "pending_confirmation"
          && !propID.isEmpty
          && !mockDS.getYAML().contains("icloud.com"),
          propText)

    let confirmSem = DispatchSemaphore(value: 0)
    final class SnapHolder: @unchecked Sendable { var snapID: String? }
    let holder = SnapHolder()
    Task {
        let applied = try? await registry.confirmProposal(id: propID, reconnectIfConnected: false)
        holder.snapID = applied?.snapshotIDBeforeApply
        confirmSem.signal()
    }
    _ = confirmSem.wait(timeout: .now() + 5)
    check("用户确认后规则写入且生成快照",
          mockDS.getYAML().contains("DOMAIN-SUFFIX,icloud.com,DIRECT") && holder.snapID != nil)

    // 通过回滚提案恢复原配置
    let (_, rbBody) = mcpPost([
        "jsonrpc": "2.0", "id": 11, "method": "tools/call",
        "params": ["name": "propose_rollback_config", "arguments": ["snapshot_id": holder.snapID ?? ""]],
    ], auth: "Bearer \(mcpToken)")
    let rbText = (((rbBody?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    let rbJSON = (try? JSONSerialization.jsonObject(with: Data(rbText.utf8))) as? [String: Any]
    let rbID = rbJSON?["proposalId"] as? String ?? ""
    let rbSem = DispatchSemaphore(value: 0)
    Task {
        _ = try? await registry.confirmProposal(id: rbID, reconnectIfConnected: false)
        rbSem.signal()
    }
    _ = rbSem.wait(timeout: .now() + 5)
    check("确认回滚后恢复原配置", !mockDS.getYAML().contains("icloud.com"))

    // 校验拦截：非法规则或 sing-box JSON 必须直接拒绝
    let (_, badRuleBody) = mcpPost([
        "jsonrpc": "2.0", "id": 12, "method": "tools/call",
        "params": ["name": "propose_add_rules", "arguments": ["rules": ["INVALID_RULE_NO_COMMA"]]],
    ], auth: "Bearer \(mcpToken)")
    check("非法分流规则被预检拦截", ((badRuleBody?["result"] as? [String: Any])?["isError"] as? Bool) == true)

    // 关闭 logs 权限后验证 tools/list 自动隐藏且 tools/call 被拒并记入审计日志
    policyBox.disable(.logs)

    let (_, listAfterDisable) = mcpPost(["jsonrpc": "2.0", "id": 4, "method": "tools/list"], auth: "Bearer \(mcpToken)")
    let toolsAfter = ((listAfterDisable?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
    check("关闭logs权限后工具列表缩减", toolsAfter.count == mcpVisible - 2, "count=\(toolsAfter.count)")

    let (_, deniedBody) = mcpPost([
        "jsonrpc": "2.0", "id": 5, "method": "tools/call",
        "params": ["name": "get_logs", "arguments": ["source": "app"]],
    ], auth: "Bearer \(mcpToken)")
    let deniedResult = deniedBody?["result"] as? [String: Any]
    check("关闭logs权限后调用被拒绝", (deniedResult?["isError"] as? Bool) == true)
    check("审计日志记录成功与拒绝",
          audit.list().contains { $0.toolName == "get_profiles_summary" && $0.outcome == .ok }
          && audit.list().contains { $0.toolName == "get_logs" && $0.outcome == .denied })

    // 19b. MCP v2 增强：Transfer-Encoding: chunked、CORS、本地自检 v2、MCPClient Streamable HTTP 与兼容 SSE
    func rawHTTP(_ payload: String) -> String {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return "" }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = mcpServer.boundPort.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { return "" }
        let bytes = Array(payload.utf8)
        _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, bytes.count, 0) }
        var resp = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            resp.append(buf, count: n)
        }
        return String(data: resp, encoding: .utf8) ?? ""
    }

    let pingBody = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#
    let hexLen = String(pingBody.utf8.count, radix: 16)
    let chunkedReq = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(mcpToken)\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n\(hexLen)\r\n\(pingBody)\r\n0\r\n\r\n"
    let chunkedResp = rawHTTP(chunkedReq)
    check("MCP支持Transfer-Encoding:chunked",
          chunkedResp.contains("HTTP/1.1 200 OK") && chunkedResp.contains("\"id\":7")
          && chunkedResp.contains("Access-Control-Allow-Origin: *"))

    let clientSem = DispatchSemaphore(value: 0)
    final class ClientCheckBox: @unchecked Sendable {
        var httpCount = 0
        var sseCount = 0
        var callOK = false
        var selfCheckCount = 0
    }
    let cbox = ClientCheckBox()
    let boundPort = mcpServer.boundPort
    Task {
        cbox.selfCheckCount = (try? await MCPServer.runLocalSelfCheck(port: boundPort, token: mcpToken)) ?? 0
        let httpTools = (try? await MCPClient.discoverTools(
            urlString: "http://127.0.0.1:\(boundPort)/mcp",
            transport: .streamableHTTP,
            bearerToken: mcpToken,
            serverID: "local",
            serverName: "梦屿"
        )) ?? []
        cbox.httpCount = httpTools.count
        let sseTools = (try? await MCPClient.discoverTools(
            urlString: "http://127.0.0.1:\(boundPort)/sse",
            transport: .sse,
            bearerToken: mcpToken,
            serverID: "local_sse",
            serverName: "梦屿SSE"
        )) ?? []
        cbox.sseCount = sseTools.count
        if let res = try? await MCPClient.callTool(
            urlString: "http://127.0.0.1:\(boundPort)/mcp",
            transport: .streamableHTTP,
            bearerToken: mcpToken,
            toolName: "get_tsubasa_status",
            arguments: [:]
        ) {
            cbox.callOK = !res.isError && res.text.contains("\"count\"")
        }
        clientSem.signal()
    }
    _ = clientSem.wait(timeout: .now() + 10)
    check("MCP本地自检v2通过", cbox.selfCheckCount > 0, "count=\(cbox.selfCheckCount)")
    check("MCPClient Streamable HTTP发现工具", cbox.httpCount > 0, "httpCount=\(cbox.httpCount)")
    check("MCPClient兼容SSE发现工具", cbox.sseCount == cbox.httpCount && cbox.sseCount > 0, "sseCount=\(cbox.sseCount)")
    check("MCPClient调用get_tsubasa_status成功", cbox.callOK)
}

// 20. OpenAIClient：思考过程（reasoning_content / <think>）、Token 消耗与服务端额度解码
do {
    let reasoningJSON = Data(#"""
    {
      "choices": [{
        "finish_reason": "stop",
        "message": {
          "role": "assistant",
          "reasoning_content": "先核对节点延迟，再判断直连规则。",
          "content": "<think>补充检查 DNS</think>\n当前连接正常。"
        }
      }],
      "usage": {
        "prompt_tokens": 1200,
        "completion_tokens": 350,
        "total_tokens": 1550,
        "completion_tokens_details": { "reasoning_tokens": 180 }
      }
    }
    """#.utf8)
    let r = try! OpenAIClient.decodeChatReply(reasoningJSON)
    check("解析思考过程", r.reasoning.contains("先核对节点延迟") && r.reasoning.contains("补充检查 DNS"), r.reasoning)
    check("正文剥离think标签", r.content == "当前连接正常。", r.content)
    check("解析Token消耗与思考Token",
          r.usage?.promptTokens == 1200 && r.usage?.totalTokens == 1550 && r.usage?.reasoningTokens == 180)

    let dsBal = Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"12.34","granted_balance":"2.00","topped_up_balance":"10.34"}]}"#.utf8)
    let q1 = try! OpenAIClient.decodeDeepSeekBalance(dsBal)
    check("解码DeepSeek余额", q1.currency == "CNY" && q1.remainingBalance == 12.34)

    let orCredits = Data(#"{"data":{"total_credits":20.0,"total_usage":4.5}}"#.utf8)
    let q2 = try! OpenAIClient.decodeOpenRouterCredits(orCredits)
    check("解码OpenRouter额度", q2.currency == "USD" && q2.remainingBalance == 15.5)

    let sfInfo = Data(#"{"data":{"balance":"8.50","totalBalance":"9.25"}}"#.utf8)
    let q3 = try! OpenAIClient.decodeSiliconFlowUserInfo(sfInfo)
    check("解码硅基流动余额", q3.currency == "CNY" && q3.remainingBalance == 9.25)
}


// 记忆保留与学习：明说即时学习、去重、台账防重复、上下文组装、整理解析
do {
    var mem = AIMemoryState()
    let learned = AIMemoryEngine.extractExplicitMemories(from: "记住：YouTube 优先走圣何塞节点")
    check("明说记忆提取", learned.count == 1, "\(learned)")
    check("普通提问不学", AIMemoryEngine.extractExplicitMemories(from: "检查当前连接状态").isEmpty)
    _ = AIMemoryEngine.mergeMemories(into: &mem, newTexts: learned.map { (text: $0, category: "偏好", source: "用户明说") })
    _ = AIMemoryEngine.mergeMemories(into: &mem, newTexts: learned.map { (text: $0, category: "偏好", source: "用户明说") })
    check("记忆去重", mem.memories.count == 1, "count=\(mem.memories.count)")
    AIMemoryEngine.recordProposalDecision(into: &mem, title: "添加规则 DOMAIN-SUFFIX,example.com,REJECT", statusRawName: "rejected")
    check("拒绝决定学习", mem.memories.contains { $0.text.contains("不要重复提出") })
    AIMemoryEngine.recordToolWork(into: &mem, toolName: "get_active_connections", argsSummary: "{}", outcome: "已返回", summary: "活跃连接 12 条")
    AIMemoryEngine.recordToolWork(into: &mem, toolName: "get_active_connections", argsSummary: "{}", outcome: "已返回", summary: "活跃连接 13 条")
    check("台账同指纹合并", mem.ledger.count == 1 && mem.ledger.first?.repeatCount == 2,
          "ledger=\(mem.ledger.count) repeat=\(mem.ledger.first?.repeatCount ?? -1)")
    let block = AIMemoryEngine.contextBlock(state: mem)
    check("上下文含防重复", block.contains("不要重复工作") && block.contains("圣何塞"))
    let parsed = AIMemoryEngine.parseConsolidationResponse(
        "```json\n{\"summary\":\"阶段摘要\",\"memories\":[{\"text\":\"偏好直连苹果服务\",\"category\":\"偏好\"}]}\n```")
    check("整理响应解析", parsed.summary == "阶段摘要" && parsed.memories.count == 1)
    var manyTurns = AIMemoryState()
    manyTurns.turns = (0..<100).map { AIPersistedTurn(role: "user", content: "第\($0)条") }
    check("上下文轮次上限", AIMemoryEngine.recentTurnsForContext(manyTurns.turns).count == 60)
    check("日志分段读取", AgentToolRegistry.logSegment("a\nb\nc\nd", offset: 1, maxLines: 2) == "b\nc")
    var streamAcc = OpenAIClient.StreamAccumulator()
    streamAcc.feed("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"想\",\"content\":\"你\"}}]}")
    streamAcc.feed(#"data: {"choices":[{"delta":{"content":"好","tool_calls":[{"index":0,"id":"c1","function":{"name":"get_logs","arguments":"{\"source\":"}}]}}]}"#)
    streamAcc.feed(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"app\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}"#)
    streamAcc.feed("data: [DONE]")
    let streamReply = streamAcc.reply()
    check("流式累积", streamReply.content == "你好" && streamReply.reasoning == "想"
          && streamReply.toolCalls.first?.name == "get_logs"
          && streamReply.toolCalls.first?.argumentsJSON.contains("app") == true
          && streamReply.usage?.totalTokens == 15, "\(streamReply)")
    check("抓包失败归类合并", AgentToolRegistry.captureFailureKey("[2027-01-01T00:00:00Z] [mitm] youtubei.googleapis.com 上游 TLS 握手失败") == AgentToolRegistry.captureFailureKey("[2027-01-01T00:01:00Z] [mitm] youtubei.googleapis.com 上游 TLS 握手失败"))
}

// 连接级抓包去广告：已知后缀高置信、关键词中置信、正常域名不误判、已拦截标记
do {
    func conn(_ host: String, rule: String = "MATCH", payload: String = "") -> ActiveConnection {
        ActiveConnection(id: host, host: host, destinationIP: "", destinationPort: "443",
                         network: "tcp", inboundType: "tun", sourceIP: "", rule: rule,
                         rulePayload: payload, chains: ["DIRECT"], upload: 100, download: 900, start: "")
    }
    let candidates = AdTrafficAnalyzer.analyze(
        connections: [
            conn("pagead2.googlesyndication.com"),
            conn("ads.example-shop.com"),
            conn("www.youtube.com"),
            conn("www.adidas.com"),
            conn("tanx.com", rule: "DOMAIN-SUFFIX", payload: "tanx.com"),
        ],
        rules: [RuleItem(index: 0, type: "DOMAIN-SUFFIX", payload: "tanx.com",
                         proxy: "REJECT", size: 0, hitCount: 3, disabled: false)])
    check("广告候选数", candidates.count == 3, "count=\(candidates.count) \(candidates.map { $0.host })")
    check("高置信整后缀规则", candidates.contains {
        $0.suggestedRule == "DOMAIN-SUFFIX,googlesyndication.com,REJECT" && $0.confidence == "high" })
    check("中置信单主机规则", candidates.contains {
        $0.suggestedRule == "DOMAIN,ads.example-shop.com,REJECT" && $0.confidence == "medium" })
    check("已拦截标记", candidates.first { $0.host == "tanx.com" }?.alreadyBlocked == true)
    check("正常域名不误判", AdTrafficAnalyzer.classify(host: "www.youtube.com") == nil
          && AdTrafficAnalyzer.classify(host: "www.adidas.com") == nil)
}


// 多模态附件消息：图片走 image_url 内容数组，纯文本保持字符串
do {
    var msg = OpenAIChatMessage(role: .user, content: "分析这个附件")
    msg.imageDataURLs = ["data:image/jpeg;base64,AAAA"]
    let obj = msg.toJSONObject()
    let parts = obj["content"] as? [[String: Any]]
    check("图片消息内容数组", parts?.count == 2 && parts?.last?["type"] as? String == "image_url")
    let plain = OpenAIChatMessage(role: .user, content: "你好").toJSONObject()
    check("纯文本消息不变", plain["content"] as? String == "你好")
}


// 模块引擎：解析、域名匹配、URL 重写、Body 改写
do {
    let text = """
    #!name=测试去广告
    #!desc=示例
    [URL Rewrite]
    ^https://api\\.example\\.com/ad/splash - reject-dict
    ^https://old\\.example\\.com/(.*) https://new.example.com/$1 302
    [Body Rewrite]
    http-response ^https://api\\.example\\.com/feed json-del data.ads data.banner
    http-response ^https://api\\.example\\.com/feed json-set data.ad null
    [Script]
    clean type=http-response pattern=^https://api\\.example\\.com/feed requires-body=true
    [Script Code clean]
    let o = JSON.parse($response.body); $done({body: JSON.stringify(o)});
    [MITM]
    hostname = %APPEND% api.example.com, *.example.com, -safe.example.com
    """
    let module = ModuleEngine.parse(id: "test", text: text)
    check("模块解析名称", module.name == "测试去广告", module.name)
    check("模块解析计数", module.urlRewrites.count == 2 && module.bodyRewrites.count == 2
          && module.scripts.count == 1 && module.mitmHostnames.count == 3,
          "url=\(module.urlRewrites.count) body=\(module.bodyRewrites.count) script=\(module.scripts.count) hosts=\(module.mitmHostnames)")
    check("脚本代码捕获", module.scripts.first?.code.contains("$done") == true)
    check("MITM 域名匹配", ModuleEngine.hostnameMatches("api.example.com", patterns: module.mitmHostnames)
          && ModuleEngine.hostnameMatches("x.example.com", patterns: module.mitmHostnames)
          && !ModuleEngine.hostnameMatches("safe.example.com", patterns: module.mitmHostnames)
          && !ModuleEngine.hostnameMatches("other.com", patterns: module.mitmHostnames))
    check("URL reject-dict", ModuleEngine.urlAction(
        for: "https://api.example.com/ad/splash", modules: [module]) == .rejectDict)
    check("URL redirect", ModuleEngine.urlAction(
        for: "https://old.example.com/a/b", modules: [module]) == .redirect("https://new.example.com/a/b"))
    let body = "{\"data\":{\"ads\":[1],\"banner\":{},\"ad\":\"x\",\"items\":[2]}}"
    let result = ModuleEngine.applyBodyRewrites(
        url: "https://api.example.com/feed", body: body, modules: [module])
    check("Body json-del/set", !result.body.contains("\"ads\"")
          && !result.body.contains("\"banner\"") && result.body.contains("\"items\"")
          && result.applied.count == 3,
          "\(result.body) applied=\(result.applied)")
}


// Surge 格式脚本行 / Map Local / QUIC 拦截规则注入
do {
    let text = """
    #!name=YT
    [Script]
    youtube.response = type=http-response, pattern=^https://youtubei\\.googleapis\\.com/youtubei/v1/(browse|next|player), requires-body=true, binary-body-mode=true, script-path=https://example.com/yt.js, timeout=10
    [Map Local]
    ^https://www\\.youtube\\.com/pagead/ data-type=text data=""
    [MITM]
    hostname = %APPEND% youtubei.googleapis.com, *.googlevideo.com
    """
    let module = ModuleEngine.parse(id: "yt", text: text)
    check("Surge脚本行解析", module.scripts.count == 1
          && module.scripts[0].binaryBody
          && module.scripts[0].scriptPath == "https://example.com/yt.js"
          && module.scripts[0].pattern.contains("youtubei"),
          "\(module.scripts)")
    check("MapLocal近似拒绝", module.urlRewrites.count == 1
          && module.urlRewrites[0].action == "reject-dict")
    let yaml = "proxies: []\nrules:\n  - MATCH,DIRECT\n"
    let injected = ConfigInjector.insertQUICBlockRules(
        yaml, hosts: module.mitmHostnames)
    check("QUIC拦截规则注入", injected.contains("AND,((DOMAIN,youtubei.googleapis.com),(NETWORK,UDP)),REJECT")
          && injected.contains("AND,((DOMAIN-SUFFIX,googlevideo.com),(NETWORK,UDP)),REJECT")
          && injected.range(of: "REJECT")!.lowerBound < injected.range(of: "MATCH")!.lowerBound,
          injected)
}


do {
    // Egern YAML 转换（自造小样本）
    let egern = """
    name: 示例增强
    description: 测试转换
    compat_arguments:
      blockAds: 'true'
      label: ''
    rules:
    - and:
        match:
        - domain_suffix:
            match: video.example.com
        - protocol:
            match: UDP
        policy: REJECT
    rewrites:
    - match: ^https://api\\.example\\.com/ad
      actions:
      - respond:
          status: 404
    - match: ^https://old\\.example\\.com/(.*)
      actions:
      - redirect:
          status: 302
          location: https://new.example.com/$1
    scriptings:
    - http_request:
        name: ex.request
        match: ^https://api\\.example\\.com/feed
        script_url: https://example.com/req.js
        env:
          _compat.$argument: '{"blockAds":{{{blockAds}}}}'
        body_required: true
        binary_body: true
    - http_response:
        name: ex.response
        match:
    ^https://api\\.example\\.com/(feed|detail)
        script_url: https://example.com/resp.js
        body_required: true
        binary_body: true
    mitm:
      hostnames:
        includes:
        - '*.video.example.com'
        - api.example.com
        excludes:
        - safe.video.example.com
    """
    let converted = ModuleEngine.convertEgernYAML(egern)
    check("Egern转换非空", converted != nil)
    let module = ModuleEngine.parse(id: "ex", text: converted ?? "")
    check("Egern名称", module.name == "示例增强", module.name)
    check("Egern QUIC规则", module.rules.contains(
        "AND,((DOMAIN-SUFFIX,video.example.com),(NETWORK,UDP)),REJECT"),
        "\(module.rules)")
    check("Egern respond转reject", module.urlRewrites.contains {
        $0.action == "reject" && $0.pattern.contains("api") },
        "\(module.urlRewrites)")
    check("Egern redirect转换", ModuleEngine.urlAction(
        for: "https://old.example.com/x", modules: [module])
        == .redirect("https://new.example.com/x"))
    check("Egern脚本数", module.scripts.count == 2, "\(module.scripts)")
    let req = module.scripts.first { $0.kind == "request" }
    check("Egern request脚本", req?.scriptPath == "https://example.com/req.js"
          && req?.binaryBody == true
          && req?.argument == "{\"blockAds\":true}",
          "\(String(describing: req))")
    let resp = module.scripts.first { $0.kind == "response" }
    check("Egern response续行match", resp?.pattern.contains("feed|detail") == true,
          "\(String(describing: resp))")
    check("Egern MITM域名", module.mitmHostnames.contains("*.video.example.com")
          && module.mitmHostnames.contains("-safe.video.example.com")
          && ModuleEngine.hostnameMatches(
              "a.video.example.com", patterns: module.mitmHostnames)
          && !ModuleEngine.hostnameMatches(
              "safe.video.example.com", patterns: module.mitmHostnames),
          "\(module.mitmHostnames)")
    check("非Egern不转换", ModuleEngine.convertEgernYAML("#!name=x\n") == nil)
    // request 脚本声明解析（argument 在行尾含 JSON）
    let line = ModuleEngine.parseScriptLine(
        "ex.req = type=http-request, pattern=^https://a\\.example\\.com/, script-path=https://example.com/r.js, argument={\"k\":1}")
    check("request脚本行解析", line?.type == "http-request"
          && line?.argument == "{\"k\":1}"
          && line?.scriptPath == "https://example.com/r.js",
          "\(String(describing: line))")
}


// 模块载荷去重+压缩：同一大脚本被 8 个条目重复内嵌（0.5.5 真机超限复现）
do {
    let bigScript = (0..<4000).map { "var x\($0) = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';" }
        .joined(separator: "\n")
    var moduleText = "#!name=big\n[Script]\n"
    for i in 0..<8 {
        moduleText += "s\(i) type=http-response pattern=^https://a\\.example\\.com/\(i) requires-body=true\n"
    }
    for i in 0..<8 {
        moduleText += "[Script Code s\(i)]\n" + bigScript + "\n"
    }
    moduleText += "[MITM]\nhostname = %APPEND% a.example.com\n"
    let encoded = ModulePayloadCodec.encode(
        caCert: Data(repeating: 1, count: 800),
        caKey: Data(repeating: 2, count: 200),
        modules: [(id: "big", text: moduleText)])
    check("载荷编码成功", encoded != nil)
    if let encoded {
        check("载荷原始超限复现", encoded.rawBytes > 524_288, "raw=\(encoded.rawBytes)")
        check("载荷压缩后远低于预算",
              encoded.encodedBytes < 100_000
              && ModulePayloadCodec.shouldIncludePayload(
                  configBytes: 6501, payloadBytes: encoded.encodedBytes),
              "encoded=\(encoded.encodedBytes) dedupSaved=\(encoded.dedupSavedBytes)")
        check("载荷去重省字节", encoded.dedupSavedBytes > 300_000,
              "dedupSaved=\(encoded.dedupSavedBytes)")
        let decoded = ModulePayloadCodec.decode(encoded.payload)
        check("载荷还原一致", decoded?.modules.first?.text == moduleText
              && decoded?.caCert.count == 800 && decoded?.caKey.count == 200)
        let parsed = decoded.map { ModuleEngine.parse(id: "big", text: $0.modules[0].text) }
        check("还原后脚本齐全", parsed?.scripts.count == 8
              && parsed?.scripts.allSatisfy { $0.code.contains("x3999") } == true)
    }
    // 超限兜底：配置保留、载荷丢弃的判定
    check("超限丢载荷保配置",
          !ModulePayloadCodec.shouldIncludePayload(configBytes: 6501, payloadBytes: 505_891)
          && ModulePayloadCodec.shouldIncludePayload(configBytes: 6501, payloadBytes: 100_000))
    check("坏载荷解码失败可见", ModulePayloadCodec.decode("{\"v\":2,\"data\":\"@@@\"}") == nil)
}


// DeepSeek 多币种余额：CNY 9.38 + USD 0.00 应取 CNY，不误报 0.00 USD
do {
    let sample = """
    {"is_available":true,"balance_infos":[
      {"currency":"USD","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"},
      {"currency":"CNY","total_balance":"9.38","granted_balance":"0.00","topped_up_balance":"9.38"}]}
    """
    let quota = try? OpenAIClient.decodeDeepSeekBalance(Data(sample.utf8))
    check("DeepSeek多币种取非零CNY", quota?.currency == "CNY"
          && abs((quota?.remainingBalance ?? -1) - 9.38) < 0.001
          && quota?.summaryText.contains("9.38 CNY") == true,
          "\(String(describing: quota))")
    let zeroSample = """
    {"balance_infos":[{"currency":"USD","total_balance":"0.00"},
                      {"currency":"CNY","total_balance":"0.00"}]}
    """
    let zeroQuota = try? OpenAIClient.decodeDeepSeekBalance(Data(zeroSample.utf8))
    check("DeepSeek全零取CNY", zeroQuota?.currency == "CNY"
          && zeroQuota?.remainingBalance == 0)
}

// 0.5.8 agent 循环 + skill + 台账作废 + MCP 自启纯逻辑
do {
    check("循环上限28步", AgentLoopPolicy.maxSteps == 28
          && AgentLoopPolicy.shouldContinue(step: 27, cancelled: false, hasToolCalls: true)
          && !AgentLoopPolicy.shouldContinue(step: 28, cancelled: false, hasToolCalls: true)
          && !AgentLoopPolicy.shouldContinue(step: 1, cancelled: true, hasToolCalls: true)
          && !AgentLoopPolicy.shouldContinue(step: 1, cancelled: false, hasToolCalls: false))
    check("进度含步数与skill",
          AgentLoopPolicy.progressText(step: 3, action: "调用 get_logs", skillName: "连接故障排查")
              .contains("第 3 步（目标 8 步内）"))
    let rules = AgentPrompt.hardRules
    check("提示词结论纪律",
          rules.contains("无握手失败原文证据不得断言证书绑定")
          && rules.contains("旧结论在修复或版本变化后必须重测")
          && rules.contains("不得引台账")
          && rules.contains("server=false 是 MITM→上游")
          && rules.contains("请求脚本运行记录或明文请求，即证明客户端解密已通")
          && rules.contains("写后验证")
          && rules.contains("propose_invalidate_ledger"))

    let builtins = AgentSkillEngine.builtinSkills
    check("内置skill六件", builtins.count == 6
          && builtins.contains { $0.name == "MITM 去广告自动化" }
          && builtins.contains { $0.name == "模块导入与远程更新" }
          && builtins.contains { $0.name == "连接故障排查" }
          && builtins.contains { $0.name == "规则与分流诊断" }
          && builtins.contains { $0.name == "Surge 手册要点" }
          && builtins.contains { $0.name == "梦屿手册" })
    let index = AgentSkillEngine.contextIndex(skills: builtins)
    check("skill索引只含名称触发不含正文",
          index.contains("MITM 去广告自动化") && !index.contains("proto 字段直方图"))
    check("skill匹配去广告",
          AgentSkillEngine.match(query: "帮我给 YouTube 去广告抓包", skills: builtins)?.id == "mitm-adblock")
    check("skill匹配连接故障",
          AgentSkillEngine.match(query: "VPN 连不上没网", skills: builtins)?.id == "connection-troubleshoot")
    var user: [AgentSkill] = []
    AgentSkillEngine.upsert(into: &user, skill: AgentSkill(
        id: "my-skill", name: "我的流程", trigger: "测试触发", body: "正文"))
    check("用户skill新增", AgentSkillEngine.merged(userSkills: user).count == 7)
    AgentSkillEngine.upsert(into: &user, skill: AgentSkill(
        id: "my-skill", name: "我的流程2", trigger: "测试触发", body: "正文2", enabled: false))
    let merged = AgentSkillEngine.merged(userSkills: user)
    check("用户skill编辑停用", merged.first { $0.id == "my-skill" }?.enabled == false
          && !AgentSkillEngine.contextIndex(skills: merged).contains("我的流程2"))
    check("用户skill删除", AgentSkillEngine.remove(from: &user, id: "my-skill")
          && AgentSkillEngine.merged(userSkills: user).count == 6)

    var mem = AIMemoryState()
    AIMemoryEngine.recordToolWork(into: &mem, toolName: "get_mitm_capture",
        argsSummary: "{}", outcome: "失败", summary: "YouTube 证书绑定死结")
    _ = AIMemoryEngine.mergeMemories(into: &mem, newTexts: [
        (text: "YouTube 证书绑定做不了", category: "诊断", source: "整理")])
    let invalidated = AIMemoryEngine.invalidateConclusions(
        into: &mem, query: "证书绑定",
        evidence: "抓包有请求脚本运行，解密已通；-9806 为 server=false 上游方向")
    let block = AIMemoryEngine.contextBlock(state: mem)
    check("台账作废计数与不注入", invalidated == 2
          && !block.contains("证书绑定死结") && !block.contains("证书绑定做不了"),
          "n=\(invalidated)")

    var task = AgentTaskState(goal: "去广告", skillName: "MITM 去广告自动化")
    task.recordStep("list_modules → 已返回")
    task.recordStep("list_modules → 已返回")
    task.setPending(["重连验证"])
    check("任务状态去重与上下文", task.doneSteps.count == 1
          && task.contextBlock.contains("不要重复做")
          && task.contextBlock.contains("重连验证"))

    check("MCP自启判定",
          MCPAutoStartPolicy.decide(desired: true, running: false, registryReady: true, trigger: "App 冷启动") == .start(reason: "App 冷启动")
          && MCPAutoStartPolicy.decide(desired: false, running: false, registryReady: true, trigger: "x") == .desiredOff
          && MCPAutoStartPolicy.decide(desired: true, running: true, registryReady: true, trigger: "x") == .alreadyRunning
          && MCPAutoStartPolicy.decide(desired: true, running: false, registryReady: false, trigger: "x") == .waitRegistry
          && MCPAutoStartPolicy.shouldCountRecovery(trigger: "App 冷启动")
          && !MCPAutoStartPolicy.shouldCountRecovery(trigger: "手动开启"))
}

// MITM 样本/去重/熔断纯逻辑
do {
    // protobuf: field1 varint=150, field2 bytes "abc"
    let proto = Data([0x08, 0x96, 0x01, 0x12, 0x03, 0x61, 0x62, 0x63])
    let emptyCT = CaptureSample.describe(body: proto, contentType: "")
    check("二进制样本空ct给直方图hex", emptyCT.contains("proto字段:1:x1") && emptyCT.contains("hex前"), emptyCT)
    let octet = CaptureSample.describe(body: proto, contentType: "application/octet-stream")
    check("二进制样本octet给直方图", octet.contains("2:x1/5B"), octet)
    let json = CaptureSample.describe(body: Data("{\"a\":1}".utf8), contentType: "application/json")
    check("JSON样本", json.contains("样本:") && json.contains("\"a\""), json)

    let deduper = FailureLogDeduper()
    let t0 = Date()
    check("去重首条打", deduper.line(key: "h|-9806", message: "失败", now: t0) != nil)
    check("去重窗口内抑制", deduper.line(key: "h|-9806", message: "失败", now: t0.addingTimeInterval(10)) == nil
          && deduper.line(key: "h|-9806", message: "失败", now: t0.addingTimeInterval(20)) == nil)
    let summary = deduper.line(key: "h|-9806", message: "失败", now: t0.addingTimeInterval(61))
    check("去重窗口汇总计数", summary?.contains("共 3 次") == true, summary ?? "nil")

    let breaker = MITMCircuitBreaker()
    var notice: String?
    for _ in 0..<5 { notice = breaker.recordFailure(host: "youtubei.googleapis.com", now: t0) }
    check("熔断阈值5次开启", notice?.contains("熔断开启") == true
          && breaker.shouldBypass(host: "youtubei.googleapis.com", now: t0.addingTimeInterval(10))
          && breaker.isOpen(host: "youtubei.googleapis.com", now: t0.addingTimeInterval(10)))
    check("熔断冷却后半开重试",
          !breaker.shouldBypass(host: "youtubei.googleapis.com", now: t0.addingTimeInterval(301)))
    breaker.recordSuccess(host: "youtubei.googleapis.com")
    check("熔断成功清零", breaker.openHosts(now: t0).isEmpty)
}

// 夭夭人格包纯逻辑
do {
    let persona = AgentPersonaEngine.resolve(selectedID: "yaoyao")
    check("人格档案加载", persona?.name == "夭夭"
          && persona?.systemPrompt.contains("称用户为「主人」") == true
          && persona?.systemPrompt.contains("先给结论") == true
          && persona?.systemPrompt.contains("已证实 / 嫌疑 / 待验证") == true
          && persona?.disclaimer.contains("不是 Muse 本人") == true
          && persona?.disclaimer.contains("接口档案所选模型") == true)
    check("人格可关回普通助手",
          AgentPersonaEngine.resolve(selectedID: AgentPersonaEngine.plainID) == nil
          && AgentPersonaEngine.resolve(selectedID: nil) == nil
          && AgentPersonaEngine.resolve(selectedID: "unknown") == nil)
    let block = persona?.contextBlock ?? ""
    check("人格种子含公开事实偏好", block.contains("mihomo")
          && block.contains("模块支持远程更新")
          && block.contains("只作参考借鉴")
          && block.contains("直链")
          && block.contains("不进聊天")
          && block.contains("受控写"))
}

// MCP 远程/Tailnet 免令牌判定
do {
    check("tailnet地址段判定", MCPAuthPolicy.isTailnet("100.100.1.2")
          && !MCPAuthPolicy.isTailnet("192.168.1.2")
          && !MCPAuthPolicy.isTailnet("100.200.1.2"))
    check("免令牌默认关须令牌", !MCPAuthPolicy.isAuthorized(
        peerIP: "100.100.1.2", authorization: nil, expectedToken: "tok",
        tailnetTokenlessEnabled: false, bindScope: .lanAndTailscale))
    check("免令牌开tailnet可免", MCPAuthPolicy.isAuthorized(
        peerIP: "100.100.1.2", authorization: nil, expectedToken: "tok",
        tailnetTokenlessEnabled: true, bindScope: .lanAndTailscale))
    check("免令牌开局域网仍须令牌", !MCPAuthPolicy.isAuthorized(
        peerIP: "192.168.1.9", authorization: nil, expectedToken: "tok",
        tailnetTokenlessEnabled: true, bindScope: .lanAndTailscale))
    check("免令牌开本机仍须令牌", !MCPAuthPolicy.isAuthorized(
        peerIP: "127.0.0.1", authorization: nil, expectedToken: "tok",
        tailnetTokenlessEnabled: true, bindScope: .lanAndTailscale))
    check("仅本机监听免令牌不生效", !MCPAuthPolicy.isAuthorized(
        peerIP: "100.100.1.2", authorization: nil, expectedToken: "tok",
        tailnetTokenlessEnabled: true, bindScope: .loopbackOnly))
    check("令牌正确放行", MCPAuthPolicy.isAuthorized(
        peerIP: "192.168.1.9", authorization: "Bearer tok", expectedToken: "tok",
        tailnetTokenlessEnabled: false, bindScope: .lanAndTailscale))
}


// 0.7.0 统计纯逻辑
do {
    check("计数差分回退为0", StatsLogic.counterDelta(previous: 100, current: 50) == 0
          && StatsLogic.counterDelta(previous: 100, current: 160) == 60
          && StatsLogic.counterDelta(previous: nil, current: 160) == 0)
    var day = UsageDay(dayKey: "2027-01-02")
    StatsLogic.applyUsage(to: &day, downloadDelta: 1000, uploadDelta: 500,
                          proxyDelta: 1200, directDelta: 300, hour: 9)
    check("用量累计与逐小时", day.total == 1500 && day.hourly[9] == 1500
          && StatsLogic.share(part: day.proxyBytes, total: day.proxyBytes + day.directBytes) == 0.8)
    let rank = StatsLogic.ranking([(name: "a.com", bytes: 10), (name: "a.com", bytes: 5),
                                   (name: "b.com", bytes: 20)])
    check("排行聚合降序", rank.first?.name == "b.com" && rank.last?.bytes == 15 && rank.last?.count == 2)
    let yaml = "proxies: []\nrules:\n    - MATCH,DIRECT\n"
    let injected = StatsLogic.injectTempRules(yaml: yaml, rules: [
        StatsLogic.TempRule(id: "1", type: "DOMAIN-SUFFIX", content: "example.com",
                            policy: "DIRECT", comment: "", enabled: true),
        StatsLogic.TempRule(id: "2", type: "DOMAIN", content: "off.com",
                            policy: "REJECT", comment: "", enabled: false)])
    check("临时规则注入跟随缩进", injected.contains("    - DOMAIN-SUFFIX,example.com,DIRECT\n    - MATCH")
          && !injected.contains("off.com"))
    let noRules = StatsLogic.injectTempRules(yaml: "proxies: []\n", rules: [
        StatsLogic.TempRule(id: "1", type: "GEOIP", content: "CN",
                            policy: "DIRECT", comment: "", enabled: true)])
    check("无rules新建", noRules.contains("rules:\n  - GEOIP,CN,DIRECT\n  - MATCH,DIRECT"))
    let events = StatsLogic.parseEvents(
        logText: "[2027-01-02T01:00:00Z] [连接] 开始连接\n[2027-01-02T02:00:00Z] [代理] 测速失败")
    check("事件解析警告标记", events.count == 2 && events.first?.isWarning == true)
    check("事件分类", StatsLogic.eventCategory("[代理] 节点测速") == "策略组"
          && StatsLogic.eventCategory("[模块] 脚本报错") == "脚本"
          && StatsLogic.eventCategory("[连接] 隧道断开") == "网络"
          && StatsLogic.eventCategory("其他事") == "其他")
    check("IP打码", StatsLogic.maskedIP("203.0.113.7") == "203.••.••.7"
          && StatsLogic.maskedIP("2001:db8:1:2:3:4:5:6") == "2001:••••:6"
          && StatsLogic.maskedIP("") == ""
          && StatsLogic.maskedIP("not-an-ip") == "••••")
    // 策略组编辑解析/写回（占位数据）
    let groupYAML = """
    proxies:
      - name: NodeA
        type: ss
    proxy-providers:
      provider1:
        type: http
    proxy-groups:
      - name: Proxy
        type: select
        proxies:
          - NodeA
          - DIRECT
        url: http://example.com/generate_204
        interval: 300
      - name: Auto
        type: url-test
        proxies: [Proxy]
    rules:
      - DOMAIN-SUFFIX,example.com,Proxy
      - MATCH,Auto
    """
    let parsedGroup = ProxyGroupEdit.parse(yaml: groupYAML, groupName: "Proxy")
    check("组解析", parsedGroup?.type == "select"
          && parsedGroup?.members == ["NodeA", "DIRECT"]
          && (parsedGroup?.extraLines.contains { $0.contains("interval: 300") } ?? false))
    check("provider解析", ProxyGroupEdit.providerNames(yaml: groupYAML) == ["provider1"])
    if var edited = parsedGroup {
        edited.name = "Main"
        edited.type = "url-test"
        edited.members = ["DIRECT", "NodeA"]
        edited.includeAllProxies = true
        edited.hidden = true
        edited.dialerProxy = "Auto"
        let out = (try? ProxyGroupEdit.applying(edited, originalName: "Proxy", to: groupYAML)) ?? ""
        check("组写回保留字段", out.contains("interval: 300")
              && out.contains("include-all-proxies: true")
              && out.contains("hidden: true")
              && out.contains("dialer-proxy:"))
        check("改名同步引用", out.contains("DOMAIN-SUFFIX,example.com,Main")
              && !out.contains(",Proxy") && !out.contains("[Proxy]")
              && out.contains("Main"))
        edited.type = "smart"
    // 0.7.3 国旗节点名转义往返：双引号 \\U 转义解析为真实 emoji，写回保留 Unicode
    let flagYAML = "proxy-groups:\n  - name: Proxy\n    type: select\n    proxies:\n      - \"\\U0001F1FA\\U0001F1F8 节点甲\"\n      - DIRECT\n"
    let flagParsed = ProxyGroupEdit.parse(yaml: flagYAML, groupName: "Proxy")
    check("国旗转义解析", flagParsed?.members.first == "\u{1F1FA}\u{1F1F8} 节点甲")
    let flagOut = (try? ProxyGroupEdit.applying(flagParsed ?? ProxyGroupEdit.Group(),
                                                originalName: "Proxy", to: flagYAML)) ?? ""
    check("国旗写回保留Unicode", flagOut.contains("\u{1F1FA}\u{1F1F8} 节点甲")
          && !flagOut.contains("\\U0001"))
    // 已损坏配置自动修复（双反斜杠字面量）
    let broken = "proxies:\n      - \"\\\\U0001F1FA\\\\U0001F1F8 节点甲\"\n"
    let (fixedYAML, fixCount) = ProxyGroupEdit.repairEscapedUnicode(broken)
    check("损坏配置自动修复", fixCount == 2 && fixedYAML.contains("\u{1F1FA}\u{1F1F8} 节点甲"))
    check("外部IP纯文本解析", StatsLogic.extractIP(from: Data("203.0.113.7\n".utf8)) == "203.0.113.7")
    check("外部IP非JSON容错", StatsLogic.extractIP(from: Data("<html>ip: 198.51.100.9</html>".utf8)) == "198.51.100.9")
        check("不支持类型拒绝", (try? ProxyGroupEdit.applying(
            edited, originalName: "Proxy", to: groupYAML)) == nil)
    } else {
        check("组解析前置", false)
    }
    check("卡片顺序合并", StatsLogic.mergedCardOrder(
        saved: ["usage", "gone"], all: ["activity", "usage", "events"])
        == ["usage", "activity", "events"])
}

// 27. MCP 多客户端预设与多方式鉴权
do {
    let agyCfg = MCPClientPreset.antigravity.renderSnippet(
        endpointURL: "http://127.0.0.1:3095/mcp", sseURL: "http://127.0.0.1:3095/sse",
        token: "tok123", includeSecret: true)
    check("反重力配置含serverUrl", agyCfg.contains("\"serverUrl\": \"http://127.0.0.1:3095/mcp\"") && agyCfg.contains("Bearer tok123"))
    let gptCfg = MCPClientPreset.gpt.renderSnippet(
        endpointURL: "http://127.0.0.1:3095/mcp", sseURL: "http://127.0.0.1:3095/sse",
        token: "tok123", includeSecret: false)
    check("GPT/Codex配置含TOML与脱敏占位", gptCfg.contains("[mcp_servers.mengyu]") && !gptCfg.contains("tok123"))
    let claudeCfg = MCPClientPreset.claude.renderSnippet(
        endpointURL: "http://127.0.0.1:3095/mcp", sseURL: "http://127.0.0.1:3095/sse",
        token: "tok123", includeSecret: true)
    check("Claude配置含type:http", claudeCfg.contains("\"type\": \"http\""))
    let museCfg = MCPClientPreset.muse.renderSnippet(
        endpointURL: "http://127.0.0.1:3095/mcp", sseURL: "http://127.0.0.1:3095/sse",
        token: "tok123", includeSecret: true)
    check("Muse配置含sseUrl", museCfg.contains("\"sseUrl\": \"http://127.0.0.1:3095/sse\""))

    check("Bearer大小写不敏感", MCPAuthPolicy.isAuthorizedRequest(
        peerIP: "127.0.0.1", headers: ["authorization": "bearer secret1"], queryParams: [:],
        expectedToken: "secret1", tailnetTokenlessEnabled: false, bindScope: .loopbackOnly))
    check("X-API-Key鉴权放行", MCPAuthPolicy.isAuthorizedRequest(
        peerIP: "127.0.0.1", headers: ["x-api-key": "secret1"], queryParams: [:],
        expectedToken: "secret1", tailnetTokenlessEnabled: false, bindScope: .loopbackOnly))
    check("查询参数?token=鉴权放行", MCPAuthPolicy.isAuthorizedRequest(
        peerIP: "127.0.0.1", headers: [:], queryParams: ["token": "secret1"],
        expectedToken: "secret1", tailnetTokenlessEnabled: false, bindScope: .loopbackOnly))
    check("协议版本协商回显", MCPServer.negotiateProtocolVersion("2024-11-05") == "2024-11-05"
          && MCPServer.negotiateProtocolVersion("2025-06-18") == "2025-06-18"
          && MCPServer.negotiateProtocolVersion("1999-01-01") == MCPServer.protocolVersion)
}

// 28. Tsubasa v2 协议支持：URI 解析、Argon2id RFC 9106 向量、YAML 旁路重写、线格式与握手加密
do {
    let rfcTag = TsubasaCrypto.argon2id(
        password: Data(repeating: 0x01, count: 32),
        salt: Data(repeating: 0x02, count: 16),
        secret: Data(repeating: 0x03, count: 8),
        associatedData: Data(repeating: 0x04, count: 12),
        iterations: 3,
        memoryKiB: 32,
        parallelism: 4,
        tagLength: 32
    )
    let rfcHex = rfcTag.map { String(format: "%02x", $0) }.joined()
    check("Tsubasa Argon2id RFC9106官方向量精确匹配",
          rfcHex == "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659",
          "got=\(rfcHex)")

    let sampleURI = "tsubasa://my%3Asecret%21pass@node.example.com:15300?obfs=tls&also=198.51.100.2:15301&ports=15300,15302#Tokyo%20Tsubasa"
    let parsed = try! TsubasaURI.parse(sampleURI)
    check("Tsubasa URI解析字段正确",
          parsed.name == "Tokyo Tsubasa"
          && parsed.server == "node.example.com"
          && parsed.port == 15300
          && parsed.password == "my:secret!pass"
          && parsed.obfs && parsed.obfsPrefix == "tls"
          && parsed.candidateEndpoints().count == 3)
    let conflict = try? TsubasaURI.parse("tsubasa://pass@example.com:443?obfs=tls&look=quic&sni=www.example.org#Bad")
    check("Tsubasa冲突参数(obfs+look)拦截", conflict == nil)
    let norm = try! ConfigStore.normalize(sampleURI)
    check("ConfigStore导入tsubasa://链接",
          norm.nodeCount == 1 && norm.yaml.contains("type: tsubasa") && norm.yaml.contains("Tokyo Tsubasa"))

    let maskedURI = SensitiveMasker.maskText("连接失败 \(sampleURI) via=relay_secret_123")
    check("SensitiveMasker脱敏tsubasa链接与via",
          !maskedURI.contains("my%3Asecret") && !maskedURI.contains("relay_secret_123") && maskedURI.contains("tsubasa://***"))

    let mixedYAML = """
    proxies:
      - name: 'Tokyo Tsubasa'
        type: tsubasa
        server: node.example.com
        port: 15300
        password: 'demo-password'
        obfs: true
        obfs-prefix: tls
        udp: true
      - {name: 'Flow Tsubasa', type: tsubasa, server: 198.51.100.5, port: 15300, password: 'p2'}
      - name: 'Normal SS'
        type: ss
        server: ss.example.com
        port: 8388
        cipher: aes-128-gcm
        password: 'p3'
    proxy-groups:
      - name: 代理
        type: select
        proxies:
          - 'Tokyo Tsubasa'
          - 'Flow Tsubasa'
          - 'Normal SS'
    rules:
      - MATCH,代理
    """
    let (rewritten, mappings) = TsubasaYAMLTools.rewriteForSidecar(yaml: mixedYAML, basePort: 3100)
    check("Tsubasa YAML提取2节点并重写为旁路socks5",
          mappings.count == 2
          && mappings[0].localPort == 3100 && mappings[1].localPort == 3101
          && !rewritten.contains("type: tsubasa")
          && rewritten.contains("port: 3100")
          && rewritten.contains("port: 3101")
          && rewritten.contains("type: ss"))
    let injectedTsubasa = ConfigInjector.inject(userYAML: mixedYAML, loopbackEnabled: true)
    check("ConfigInjector自动重写Tsubasa节点供mihomo加载",
          !injectedTsubasa.contains("type: tsubasa") && injectedTsubasa.contains("type: socks5"))

    let encodedPkt = TsubasaWire.encodeDataPacket(pn: 42, back: 0, frames: [
        TsubasaWire.StreamFrame(kind: TsubasaWire.frameOpen, id: 1, data: Data("example.com:443".utf8)),
        TsubasaWire.StreamFrame(kind: TsubasaWire.frameData, id: 1, offset: 0, data: Data("GET / HTTP/1.1".utf8), fin: true),
    ])
    let decodedPkt = TsubasaWire.parseStreamPacket(encodedPkt)
    check("Tsubasa流包编解码往返",
          decodedPkt?.pn == 42 && decodedPkt?.frames.count == 2
          && decodedPkt?.frames[0].kind == TsubasaWire.frameOpen
          && String(data: decodedPkt?.frames[0].data ?? Data(), encoding: .utf8) == "example.com:443"
          && decodedPkt?.frames[1].fin == true)

    let dummyPSK = Data(repeating: 0x5A, count: 32)
    let tlsMask = TsubasaPacketMask(psk: dummyPSK, enabled: true, prefix: "tls")
    let samplePlain = Data("tsubasa-v2-payload".utf8)
    let wrapped = tlsMask.wrap(samplePlain)
    check("Tsubasa obfs=tls 掩码加解密与伪TLS头",
          wrapped.count == 17 + samplePlain.count
          && wrapped[0] == 0x17 && wrapped[1] == 0x03 && wrapped[2] == 0x03
          && tlsMask.unwrap(wrapped) == samplePlain)

    let clientEph = Curve25519.KeyAgreement.PrivateKey()
    let initPkt = try! TsubasaSessionKeys.makeInitPacket(psk: dummyPSK, ephemeralKey: clientEph)
    check("Tsubasa v2握手Init包长度合法", (128...280).contains(initPkt.count))
}

// CONNECT 响应解析：状态码 + 粘包剩余字节 + ISO-8859-1 容错
do {
    let connectSample = Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8) + Data([0x16, 0x03, 0x01])
    let connectParsed = ConnectResponse.parse(connectSample)
    check("connect状态码", connectParsed?.status == 200)
    check("connect剩余字节", connectParsed?.leftover == Data([0x16, 0x03, 0x01]))
    check("connect不完整", ConnectResponse.parse(Data("HTTP/1.1 200 OK\r\n".utf8)) == nil)
    check("connect非200", ConnectResponse.statusCode(headerBlock: "HTTP/1.1 403 Forbidden") == 403)
    var latin1 = Data("HTTP/1.1 200 OK\r\nX-Note: caf".utf8)
    latin1.append(0xE9) // ISO-8859-1 'é'
    latin1.append(Data("\r\n\r\n".utf8))
    check("connect ISO-8859-1容错", ConnectResponse.parse(latin1)?.status == 200)
}

// 0.8.1 全面审计回归自测
do {
    // 1. ModuleEngine: CRLF、#!arguments= 占位替换、JS 内 [...] 行不截断、jsonSet nan 不崩溃
    let crlfMod = "#!name=CRLF测试\r\n#!arguments=flag:true,host:api.demo.com\r\n[Script]\r\ns1 = type=http-response, pattern=\"^https://{{{host}}}/v1\", requires-body=true, debug=1, argument='{\"f\":{{{flag}}}}'\r\n[Script Code s1]\r\nconst arr = [\r\n[1, 2, 3]\r\n];\r\n$done({body: JSON.stringify(arr)});\r\n[MITM]\r\nhostname = %INSERT% api.demo.com:443\r\nhostname-disabled = blocked.demo.com\r\n"
    let parsedCRLF = ModuleEngine.parse(id: "crlf", text: crlfMod, keepRawText: false)
    check("0.8.1 CRLF+#!arguments+debug解析",
          parsedCRLF.scripts.count == 1
          && parsedCRLF.scripts[0].pattern == "^https://api.demo.com/v1"
          && parsedCRLF.scripts[0].argument == "{\"f\":true}"
          && parsedCRLF.scripts[0].code.contains("[1, 2, 3]")
          && parsedCRLF.scripts[0].code.contains("$done")
          && parsedCRLF.mitmHostnames == ["api.demo.com"]
          && parsedCRLF.rawText.isEmpty,
          "\(parsedCRLF)")

    let nanSet = ModuleEngine.jsonSet("{\"a\":1}", path: "a", rawValue: "nan")
    check("0.8.1 jsonSet nan按字符串不崩溃", nanSet?.contains("\"nan\"") == true, "\(String(describing: nanSet))")
    let arrSet = ModuleEngine.jsonSet("[{\"x\":1}]", path: "0.x", rawValue: "2")
    check("0.8.1 jsonSet 保留根数组", arrSet?.contains("2") == true && arrSet?.hasPrefix("[") == true, "\(String(describing: arrSet))")

    // 2. Egern YAML: 带引号 '_compat.$argument'、>- 折叠块标量、原生 env、trailing compat_arguments
    let egernAdv = """
    name: Egern高级测试
    scriptings:
    - http_response:
        name: adv.resp
        match: >-
          ^https://api\\.example\\.com/
          (v1|v2)/feed
        script_url: https://example.com/adv.js
        env:
          '_compat.$argument': '{"block":{{{blockAds}}}}'
        body_required: true
    - http_request:
        name: adv.env
        match: ^https://api\\.example\\.com/native
        script_url: https://example.com/native.js
        env:
          debug: true
          tag: hello
    rewrites:
    - match: ^https://api\\.example\\.com/r1
      actions:
      - redirect:
          location: https://new.example.com/r1
          status: 302
    compat_arguments:
      blockAds: 'true'
    mitm:
      hostnames:
        includes: [api.example.com, '*.cdn.example.com']
    """
    let convAdv = ModuleEngine.convertEgernYAML(egernAdv)
    let modAdv = ModuleEngine.parse(id: "adv", text: convAdv ?? "")
    check("0.8.1 Egern高级语法转换",
          modAdv.scripts.count == 2
          && modAdv.scripts[0].pattern == "^https://api\\.example\\.com/(v1|v2)/feed"
          && modAdv.scripts[0].argument == "{\"block\":true}"
          && (modAdv.scripts[1].argument?.contains("\"tag\":\"hello\"") == true)
          && modAdv.urlRewrites.count == 1
          && modAdv.mitmHostnames.contains("*.cdn.example.com"),
          "\(modAdv)")

    // 3. TsubasaSpec: obfs=none 保持 obfs=true、?ip= 写入 sidecar 并置顶、uvarint 溢出不崩溃
    let noneObfsNode = try! TsubasaURI.parse("tsubasa://pass@node.example.com:443?obfs=none&ip=1.2.3.4#DirectIP")
    check("0.8.1 Tsubasa obfs=none与?ip=",
          noneObfsNode.obfs == true && noneObfsNode.obfsPrefix == "none"
          && noneObfsNode.ip == "1.2.3.4"
          && noneObfsNode.candidateEndpoints().first?.host == "1.2.3.4")
    let badVarintPkt = Data([0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
    check("0.8.1 Tsubasa uvarint溢出安全拒绝", TsubasaWire.parseStreamPacket(badVarintPkt) == nil)

    // 4. ConfigInjector: Tsubasa 域名注入 fake-ip-filter + 不生成重复 rules:
    let noRulesYAML = "proxies:\n  - name: T1\n    type: tsubasa\n    server: ts.example.com\n    port: 443\n    password: secret\n"
    let injTsubasa = ConfigInjector.inject(
        userYAML: noRulesYAML, loopbackEnabled: true,
        quicBlockHosts: ["api.example.com"],
        extraRules: ["DOMAIN,ad.example.com,REJECT"]
    )
    let rulesCount = injTsubasa.components(separatedBy: "\nrules:").count - 1 + (injTsubasa.hasPrefix("rules:") ? 1 : 0)
    check("0.8.1 ConfigInjector fake-ip-filter与单rules段",
          injTsubasa.contains("ts.example.com")
          && injTsubasa.contains("DOMAIN,ad.example.com,REJECT")
          && rulesCount == 1,
          "rulesCount=\(rulesCount)\n\(injTsubasa)")

    // 5. ConfigStore: 畸形链接不越界崩溃 + 纯字母数字老式 ss:// + Reality short-id 引号
    check("0.8.1 ConfigStore 畸形vmess/ss不崩溃",
          (try? ConfigStore.normalize("vmess://")) == nil
          && (try? ConfigStore.normalize("ss://#")) == nil)
    let legacySSPayload = Data("aes-256-gcm:pass123@1.2.3.4:8388".utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "")
    let legacySSNorm = try? ConfigStore.normalize("ss://\(legacySSPayload)#Legacy")
    check("0.8.1 ConfigStore 纯字母数字老式ss://",
          legacySSNorm?.nodeCount == 1 && legacySSNorm?.yaml.contains("1.2.3.4") == true)
    let vlessSid = try? ConfigStore.normalize("vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443?security=reality&pbk=abc&sid=01234567#R")
    check("0.8.1 ConfigStore Reality short-id加引号",
          vlessSid?.yaml.contains("short-id: '01234567'") == true
          || vlessSid?.yaml.contains("short-id: \"01234567\"") == true)

    // 6. StatsLogic.extractIP 拒绝 :: / 时间戳，接受合法 IPv4/IPv6
    check("0.8.1 StatsLogic.extractIP 拒绝误匹配",
          StatsLogic.extractIP(from: Data("<html>:: 12:34:56 error</html>".utf8)) == nil
          && StatsLogic.extractIP(from: Data("ip=2001:db8::1".utf8)) == "2001:db8::1"
          && StatsLogic.extractIP(from: Data("999.1.2.3 and 1.1.1.1".utf8)) == "1.1.1.1")

    // 7. MCPAuthPolicy CGNAT 防绕过 + MCPClient SSE id 匹配 + OpenAIClient reasoning 去重 + ClashAPIClient null footprint
    check("0.8.1 MCPAuthPolicy 非utun拒绝CGNAT免令牌",
          !MCPAuthPolicy.isAuthorizedRequest(
              peerIP: "100.64.1.2", headers: [:], queryParams: [:],
              expectedToken: "tok", tailnetTokenlessEnabled: true,
              bindScope: .lanAndTailscale, localIsTailscaleUtun: false))
    let sseNotifFirst = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}\n\n".utf8)
    let parsedSSE = MCPClient.parseSSEFirstJSONMessage(from: sseNotifFirst, expectedID: 2)
    check("0.8.1 MCPClient SSE 跳过通知匹配id", (parsedSSE?["id"] as? NSNumber)?.intValue == 2)
    check("0.8.1 MCPClient rpcError/401不回退SSE",
          !MCPClient.shouldRetryNextTransport(for: MCPClientError.rpcError(-32601, "Method not found"))
          && !MCPClient.shouldRetryNextTransport(for: MCPClientError.httpStatus(401, "unauth")))
    var acc = OpenAIClient.StreamAccumulator()
    acc.feed("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"思考\",\"reasoning\":\"思考\",\"content\":\"答\"}}]}")
    check("0.8.1 OpenAIClient reasoning不双倍重复", acc.reasoning == "思考" && acc.content == "答")
    let memNull = try? ClashAPIClient.decodeMemory(Data("{\"inuse\":1024,\"oslimit\":0,\"footprint\":null}".utf8))
    check("0.8.1 ClashAPIClient footprint:null不误作0", memNull?.footprint == nil)

    // 8. MITMResilience: 熔断器单探针 + 64KB 文本预览
    let cb = MITMCircuitBreaker()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    for _ in 0..<MITMCircuitBreaker.failureThreshold {
        _ = cb.recordFailure(host: "h.example.com", now: t0)
    }
    let t1 = t0.addingTimeInterval(MITMCircuitBreaker.cooldownSeconds + 1)
    check("0.8.1 熔断器半开单探针",
          !cb.shouldBypass(host: "h.example.com", now: t1)
          && cb.shouldBypass(host: "h.example.com", now: t1))
    cb.recordSuccess(host: "h.example.com")
    check("0.8.1 熔断器成功后恢复", !cb.shouldBypass(host: "h.example.com", now: t1))
    let bigJSON = Data(repeating: UInt8(ascii: "a"), count: 70_000)
    let desc = CaptureSample.describe(body: bigJSON, contentType: "application/json")
    check("0.8.1 CaptureSample >64KB文本不误判protobuf",
          desc.contains("文本样本") && !desc.contains("proto字段") && !desc.contains("二进制样本"),
          desc)

    // 9. 0.8.2 ProxyMatchDomainBuilder: 仅 MITM 收窄 matchDomains，排除负规则与带端口；回环或含明文 HTTP rewrite 回退全域名
    let ytDomains = ProxyMatchDomainBuilder.matchDomains(
        mitmHostnames: ["*.googlevideo.com", "www.youtube.com", "s.youtube.com", "youtubei.googleapis.com", "m.youtube.com", "-redirector*.googlevideo.com"],
        loopbackEnabled: false,
        urlRewritePatterns: ["^https://youtubei\\.googleapis\\.com/youtubei/v1/ad"])
    check("0.8.2 YouTube MITM 收窄 matchDomains",
          ytDomains == ["googlevideo.com", "www.youtube.com", "s.youtube.com", "youtubei.googleapis.com", "m.youtube.com"],
          "\(ytDomains)")
    let loopbackDomains = ProxyMatchDomainBuilder.matchDomains(
        mitmHostnames: ["*.googlevideo.com"],
        loopbackEnabled: true)
    check("0.8.2 回环开启回退全域名", loopbackDomains == [""], "\(loopbackDomains)")
    let httpRewriteDomains = ProxyMatchDomainBuilder.matchDomains(
        mitmHostnames: ["*.googlevideo.com"],
        loopbackEnabled: false,
        urlRewritePatterns: ["^http://ads\\.example\\.com/"])
    check("1.0.2 明文HTTP改写不回退全域名", httpRewriteDomains == ["googlevideo.com"], "\(httpRewriteDomains)")
    let wildcardAll = ProxyMatchDomainBuilder.matchDomains(
        mitmHostnames: ["*"],
        loopbackEnabled: false)
    check("1.0.2 通配*跳过不接管", wildcardAll == [], "\(wildcardAll)")
}

if failures > 0 {
    fatalError("自测失败 \(failures) 项")
}
print("全部自测通过")
