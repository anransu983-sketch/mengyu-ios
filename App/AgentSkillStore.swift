import Foundation

// MARK: - Agent Skill 机制（内置手册 + 用户自定义，纯 Foundation 可自测）
//
// 设计：
// - 上下文每轮只注入已启用 skill 的「名称 + 触发说明」索引，正文按需 load_skill 加载，不全量塞。
// - skill 只指导流程，不得绕过受控写预览确认与密钥打码；手册不得含真实凭据。
// - 用户 skill 存主 App 沙盒 JSON；内置 skill 随 App 出厂、不可删（可停用状态存用户侧覆盖表）。

struct AgentSkill: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    /// 触发说明：一句话写清什么任务该用它（进上下文索引）。
    var trigger: String
    /// 手册正文（按需加载）。
    var body: String
    var enabled: Bool = true
    var isBuiltin: Bool = false
    var updatedAt: Date = Date()
}

enum AgentSkillEngine {
    static let builtinSkills: [AgentSkill] = [
        AgentSkill(
            id: "mitm-adblock",
            name: "MITM 去广告自动化",
            trigger: "用户要给某个 App 去广告、抓包改包、写/改 MITM 模块、YouTube 等流媒体去广告时使用",
            body: """
            【MITM 去广告自动化手册】
            流程（多步自主推进，每步看工具结果再决定下一步，不要一步就下结论）：
            1. list_modules 查改包开关、CA 是否生成、已启用模块与 MITM 域名；CA 未生成/未信任时引导用户去「工具 → 模块与改包」完成一次性安装信任，你无法代办，但其余步骤照常推进。
            2. 抓包为 0 先查前置条件：改包开关、CA、已启用模块是否带目标域名、是否断开重连过。没有已启用模块带目标域名时抓包必然为 0——先 write_module 写只带 [MITM] 域名清单的抓包模块（enable=true 提交启用提案），等用户确认并重连后再抓。
            3. get_mitm_capture 看真实接口、状态码与广告字段；抓包无目标域名流量（如无 youtubei、只剩 OCSP）时先 list_modules 确认熔断透传与模块启用状态，暂停并提示用户新开目标 App 产生流量再读，不要空转反复读日志。只根据真实抓包写改写，不凭空编域名和字段。二进制 protobuf 接口用 binary_body 脚本：$response.body 是 Uint8Array（也兼容 bodyBase64 + atob/btoa），$done 可回 Uint8Array/bodyBase64，$done({}) 表示保持原响应；console.log 会回传隧道日志，探针脚本靠它验证。普通 http-response 脚本命中二进制响应也会自动按 binary 执行。判断脚本跑没跑先看日志里的「响应脚本 X 命中」与 console 行，没有命中行说明 pattern 没对上或流量没进 MITM，不要断言响应脚本管道未通。先看抓包里的 proto 字段直方图再写字段级改写。已实证事实（不要再推翻重查）：TextEncoder/TextDecoder/URLSearchParams 已注入脚本环境；请求体 gzip 已自动解压；脚本 argument 参数能正常下发（日志「已加载脚本」行带 argument 字节数）；YouTube 响应脚本命中且改写后顶层字段 777 仍可能残留，此时查脚本功能开关参数与字段处理逻辑，不要断言管道未通或证书绑定。隧道整条断开先查崩溃报告与内存状态行，不要只盯模块。
            4. write_module 写模块并启用（提案经用户确认生效），提醒断开重连；重连后让用户打开目标 App，再 get_mitm_capture 验证改写命中。没命中就读日志定位（域名没覆盖/脚本报错/字段不对/QUIC 未拦截），改一轮再验，不要宣布不可能。
            证据纪律（硬规则）：
            - 无握手失败原文证据不得断言证书绑定/SSL Pinning。看到 -9806 先分方向：server=false 是 MITM→上游方向失败（上游 TLS/代理链问题），不是客户端拒绝我们的证书；server=true 才是客户端→MITM 方向。
            - 抓包里有请求脚本运行记录或明文请求，即证明客户端解密已通，不要再说证书不被信任/绑定死结。
            - 旧台账结论在修复或版本变化后必须重测，不得引台账旧结论拒绝执行；新证据推翻旧结论时用 propose_invalidate_ledger 作废并写明证据。
            - YouTube 等主流 App 在 Surge/Loon/Egern 上靠 MITM + QUIC(UDP) 拦截回落 TCP + youtubei 二进制脚本去广告是成熟做法，不要说做不了。
            """,
            isBuiltin: true),
        AgentSkill(
            id: "module-import-update",
            name: "模块导入与远程更新",
            trigger: "用户要导入 Surge/Loon/Egern 模块链接、更新远程模块、或模块导入后不生效时使用",
            body: """
            【模块导入与远程更新手册】
            1. 先 list_modules 看已有模块与远程来源，避免重复导入同一模块。
            2. 远程模块手动更新用 propose_update_remote_module 提交提案（预览显示模块名与来源域名），用户确认后拉取；失败保留旧版，把失败原因如实告诉用户，不要假装已更新。
            3. 导入新模块：用户给链接时走模块页导入或 write_module 保存正文；Surge/Loon/Egern YAML 格式梦屿会自动转换，转换后核对 parseErrors 与 MITM 域名清单，缺 [MITM] 域名时改包不会生效。
            4. 启用/停用用 set_module_enabled 提案；任何模块变更后都要断开重连 VPN 才生效，确认后回读 list_modules 核对启用状态，并提示用户重连验证。
            5. 更新后验证：重连后 get_mitm_capture 看改写是否命中；没命中先查域名覆盖与脚本错误，再决定改模块还是回退旧版。
            """,
            isBuiltin: true),
        AgentSkill(
            id: "connection-troubleshoot",
            name: "连接故障排查",
            trigger: "VPN 连不上、首连失败、连接后没网、断开重连异常、载荷超限、规则解析失败时使用",
            body: """
            【连接故障排查手册】
            1. 先 get_connection_status + get_logs(source=both) 拿真实状态与日志原文，按日志定案，不要猜。
            2. 已知坑对照：
               - 首连 NEVPNConnectionErrorDomain 12：多为扩展首拉起失败，梦屿已内置自动重试；日志里第二次连接成功即已恢复，不要当死结。
               - MITM 载荷超限：日志会写「模块载荷过大，改包未启用，连接不受影响」——这是丢改包保连接的兜底，连接本身没坏；处理是精简模块脚本体积，不是查证书。
               - 规则解析失败（parse config rules 错误）：多为注入规则缩进与配置不一致或规则语法错，定位到具体行改配置，不要归因到节点或证书。
               - -9806 握手失败：先分方向，server=false 是上游方向（查上游代理链/节点），server=true 才查客户端信任；无原文证据不得断言证书绑定。
               - 抓包为 0：先查改包开关/CA/已启用模块域名/是否重连，前置没满足时抓包必然为 0。
            3. 改完任何配置/开关后回读状态验证，并提示用户断开重连；验证失败先读日志定位再改一轮，不要直接宣布不可能。
            4. 旧结论在修复/版本变化后必须重测；被新证据推翻的台账结论用 propose_invalidate_ledger 作废。
            """,
            isBuiltin: true),
        AgentSkill(
            id: "rules-routing-diagnosis",
            name: "规则与分流诊断",
            trigger: "某域名/ App 走错出口、直连代理不对、规则不命中、要加分流规则或查 DNS 解析时使用",
            body: """
            【规则与分流诊断手册】
            1. match_rule 测目标域名当前命中哪条规则、目标策略与出站链路；explain_dns 看解析应答与上游，区分是规则问题还是 DNS 问题。
            2. get_rule_hits 看实际命中排行，get_rules 按关键词查已加载规则顺序——规则自上而下首个命中生效，新规则要插在更宽泛规则之前。
            3. get_proxy_groups 看策略组当前选中节点；需要换节点用 propose_select_proxy，要测速选最快用 propose_fastest_proxy（测速结果预览后用户确认）。
            4. 加规则用 propose_add_rules（预览确认后生效，自动留回滚快照）；改完回读 get_rules 或 match_rule 验证命中，并提示重连后复测实际流量。
            5. 域名级去广告用 analyze_ad_traffic 找广告域名再 propose_add_rules 加 REJECT；与内容同域混排的广告域名级拦不掉，转 MITM 去广告 skill，不要硬加规则。
            """,
            isBuiltin: true),
        AgentSkill(
            id: "surge-manual",
            name: "Surge 手册要点",
            trigger: "写/改 Surge 格式模块或脚本、判断脚本为什么没命中、MITM 域名清单、QUIC、max-size、requires-body、binary-body-mode 时使用",
            body: """
            【Surge 手册要点（manual.nssurge.com，梦屿对照版）】
            脚本声明：name = type=http-response,pattern=正则,script-path=路径或URL,requires-body=true。七种 type：http-request/http-response/rule/dns/event/cron/generic；梦屿目前只实现 http-request 与 http-response，其余类型不要假装能跑。
            命中规则（Surge 口径，写模块时按此预期）：同一请求最多跑一个 http-request 和一个 http-response 脚本，只跑按顺序第一个命中的；改写类（URL/Header/Body Rewrite）可多条依次生效。处理顺序：Header Rewrite → URL Rewrite → Body Rewrite → Script。Map Local 命中直接回本地响应不走上游（梦屿未实现）。
            参数：timeout 默认 5 秒，超时未 $done 会被终止；requires-body=true 才缓冲整包 body，不开只能改头；max-size 默认 iOS 1MB，响应超限 Surge 直接透传跳过脚本、请求超限断连接，-1 为不限；binary-body-mode=true 时 body 是 Uint8Array，headers 是 {field,value} 数组保重复头；argument 以 $argument 暴露；script-update-interval 默认 86400 秒远程脚本自动更新。
            MITM：只解密 hostname 清单内域名；通配 * ?，- 前缀排除且按顺序匹配（排除放前面），裸域名只匹配 443 端口、example.com:8443 指定端口、:0 全部端口；auto-quic-block 默认开，QUIC 命中 MITM 域名自动拦截回落 HTTP/2 或 1.1 才能解密；h2=true 才做 HTTP/2 MITM。客户端握手完成却不发请求就断开，Surge 日志会提示疑似证书绑定——没有这类原文证据不要断言绑定。
            引擎与内存：JSC 在隧道扩展进程内跑、占扩展内存，Surge 最多 2 个并行其余排队；WebView 独立进程不占扩展内存且有 WebAPI（fetch/crypto/TextDecoder）。梦屿是 JSC 串行执行，脚本要写得轻、pattern 要窄，requires-body 只给必要 URL 开，大 body 整包进内存是扩展被系统杀的主因之一。
            排查脚本没生效按序查：①域名在不在 MITM 清单（含排除项顺序与端口）；②pattern 是否匹配完整 URL（https://host/path 形式）；③requires-body 开没开；④body 是否超 max-size 被透传跳过；⑤是否被排在前面的另一个脚本先命中；⑥QUIC 没回落、流量根本没进 HTTP 引擎；⑦脚本异常或超时，看日志 console 与异常行。
            """,
            isBuiltin: true),
        AgentSkill(
            id: "mengyu-manual",
            name: "梦屿手册",
            trigger: "用户问梦屿怎么用、某个功能在哪、配置/规则/模块语法、脚本 API、工具清单、故障排查时使用；回答梦屿自身问题先加载本手册",
            body: """
            # 梦屿手册

            梦屿是 iOS 代理工具：mihomo 内核分流，MITM 改包引擎兼容 Surge/Egern 模块，内置 AI agent 与 MCP 服务端。本文档与 App 同步更新，写清每个功能怎么用、边界在哪、坏了怎么查。不写假功能：没实现的明确标注未实现。

            当前基线：0.8.6 (45)。内核 mihomo 1.19.35。

            ## 1. 快速开始

            1. 导入配置：粘贴订阅链接或导入 Clash YAML 文件。http 明文订阅已放行。
            2. 点连接。首连偶发系统错误 12 是扩展首拉起失败，梦屿自动重试一次，第二次成功即正常。
            3. 首页左右滑动分页：状态 / 流量 / 工具 / 设置。连接开关常驻顶部。
            4. 外部 IP 默认打码，点眼睛临时显示，离开页面自动隐藏。

            ## 2. 配置与节点

            - 多配置档案，可切换、编辑、删除；改配置后重连生效。
            - 策略组：点节点卡选择，卡片显示最近 24 次真实测速曲线与分档延迟（<180ms 绿、<450ms 橙、≥450ms 红），数据不足不画假曲线。
            - 测全部：串行测当前可见策略组。
            - 节点详情：大曲线、最低/平均/最高延迟、单独测速、换图标。
            - 策略组编辑真写回 proxy-groups；内核不支持的类型（Smart/Subnet）明示不保存，不假保存。改名同步引用。
            - Tsubasa 节点：本地 SOCKS5 旁路接入 mihomo，TCP/UDP 均支持，断线自动重连。Tsubasa 为源码可见非商业许可，仅私人使用。

            ## 3. 规则与 DNS

            - 规则自上而下首个命中生效；新规则插在更宽泛规则之前。
            - 临时规则真注入内核，重启失效。
            - DNS 缓存可查看与清空；泄漏检测、网络诊断在工具页。
            - 防送中：检测原生实现加向导，不做伪造定位。

            ## 4. 模块与 MITM 改包

            ### 4.1 前置条件（缺一不可）

            1. 工具 → 模块与改包，生成 CA 并在系统设置安装、开启完全信任。证书只能你亲手信任，App 代办不了。
            2. 启用带目标域名的模块。
            3. 断开重连 VPN，载荷下发后才生效。状态显示「当前连接已生效」才算数，「待重连生效」就是还没生效。

            ### 4.2 模块格式

            - Surge/Loon 格式：`[MITM]` 域名清单、`[Script]` 脚本、`[URL Rewrite]`、`[Header Rewrite]`、`[Body Rewrite]`。
            - Egern YAML 格式自动转换：scriptings 的 http_request/http_response、rewrites、mitm 域名、compat 参数。
            - 远程模块：填链接导入，脚本自动内嵌；记住源链接，可手动更新或启动自动更新，更新失败保留旧版并报原因。
            - 远程脚本下载先走本地代理再直连，失败报具体原因。

            ### 4.3 脚本环境

            - 类型：http-request、http-response。Surge 的 rule/dns/event/cron/generic 未实现，不要写。
            - `$request` / `$response` / `$done` / `$argument` 按 Surge 口径；`$done({})` 表示保持原样。
            - binary-body-mode：`$response.body` 是 Uint8Array，也兼容 bodyBase64；普通脚本命中二进制响应自动按 binary 执行。
            - 已注入：console（回传隧道日志）、atob/btoa、TextEncoder/TextDecoder、URLSearchParams、同步版 setTimeout 等、$environment、$script、$persistentStore（不落盘）、$notification（空操作）。
            - 请求体 gzip 自动解压后再给脚本。
            - 脚本串行执行；pattern 写窄，只给必要 URL 开 body，大 body 整包进内存是扩展被系统杀的主因之一。
            - 上游连续失败 5 次熔断：该域名透传 300 秒保可用，冷却后自动重试。

            ### 4.4 QUIC

            MITM 域名自动注入 QUIC/UDP 拦截规则，逼客户端回落 TCP 才能解密。注入行缩进跟随你的配置。

            ### 4.5 排查脚本没生效（按序查）

            1. 域名在不在 MITM 清单，排除项（- 前缀）顺序对不对。
            2. pattern 是否匹配完整 URL（https://host/path 形式，不带 :443）。
            3. 日志有没有「响应脚本 X 命中」行。没有命中行是 pattern 没对上或流量没进 MITM，不是管道坏了。
            4. 脚本异常行：看 console 与异常信息。
            5. body 是否超限被跳过（日志会写原因）。
            6. QUIC 没回落，流量没进改包代理。
            7. -9806 分方向：server=false 是梦屿到上游失败，server=true 才是客户端到梦屿。没有握手失败原文不要断言证书绑定。

            ## 5. 内置 AI 助手

            - 接口档案：OpenAI 兼容接口，预置 DeepSeek/OpenAI/Claude 兼容/Gemini/OpenRouter 等；Key 只存钥匙串打码显示。模型在档案里改，拉模型列表或手填。
            - 复杂排查用强模型（如 deepseek-v4-pro），flash 适合日常问答，推理明显弱一截。
            - agent 多步调工具自主推进，进度可见可中断；同工具同参数不重复执行；思考模型的 reasoning 原样回传不断链。
            - 记忆：对话历史与长期记忆落盘，重启不丢；工作台账防重复；旧结论被新证据推翻可作废。
            - skill 手册：MITM 去广告自动化、模块导入与远程更新、连接故障排查、规则与分流诊断、Surge 手册要点；可自定义启停。skill 只指导流程，绕不过受控写确认。
            - 受控写：改配置/规则/模块/开关先出提案预览，你确认才生效，自动留回滚快照。
            - 额度：今日/本月用量、服务端余额查询、双阈值提醒。余额不足（402）充值后点任务卡「继续」续跑，不用重来。
            - 附件：图片/视频帧/文本文件可上传分析，图片需视觉模型，纯文本模型读不了会明说。

            ## 6. MCP 服务端

            - 与内置 AI 共用同一套工具（只读加受控写），外部 AI 客户端可连。
            - 默认监听本机，可切局域网/Tailnet；令牌鉴权，Tailnet 免令牌默认关。
            - 冷启动自动拉起，与 VPN 连接状态解耦。
            - 注意 iOS 同时只允许一个 VPN，Tailscale 与梦屿会互顶：远程查状态改配置可以，抓包验证靠内置 agent。

            ## 7. 工具页

            最近请求、DNS 缓存、网络诊断、流量统计、日志簿、泄漏检测、性能记录、网络场景、端口扫描、WHOIS、蜂窝流量上限提醒、通知历史。没有数据源的功能不做假入口（pcap、Wi-Fi 时间轴、NAT、局域网扫描未实现）。

            ## 8. 本地回环

            回环代理供 BariStore 等本地回流使用；10.7.0.1 式回流。Egern 已删除此功能，梦屿保留。

            ## 9. 常见问题

            - 连上就断：先看崩溃报告（设置 → 隐私与安全性 → 分析与改进 → 分析数据，找 PacketTunnel 开头）。0.8.5 已修信号量提前释放崩溃与监听 fd 竞态。
            - 抓包为 0：改包开关、CA 信任、模块带不带目标域名、是否重连，四项逐个核。
            - 广告还在：脚本命中且改写不等于广告字段被删，看抓包字段直方图与脚本参数开关。
            - AI 老断：请求绕系统代理一跳经 TUN 分流、流式输出、自动重试；仍失败点任务卡继续。
            - 余额显示 0：先手动刷新额度，多币种取非零/CNY 条目。

            ## 10. 已知边界

            - App Group 共享容器不可用（证书固定 group 不含梦屿），小组件数据共享受限。
            - MITM 只做 HTTP/1.1，h2 MITM 未实现；证书绑定的 App 解密不了，只能把域名移出清单透传。
            - 脚本无超时强制终止，死循环脚本会占住改包串行锁，写脚本避免无限循环。
            - 一键建节点、SSH 终端不在梦屿内（终端是独立 App 琳终端）。

            ---

            # 扩充篇

            ## 11. 配置格式（Clash YAML）

            梦屿配置是标准 Clash/mihomo YAML，订阅与手写通用。核心段：

            ```yaml
            proxies:          # 节点列表
              - name: 节点名
                type: vless   # vmess/trojan/ss/hysteria2/tuic/anytls/wireguard 等 mihomo 支持的协议
                server: example.com
                port: 443
            proxy-groups:     # 策略组
              - name: Proxy
                type: select  # select 手动 / url-test 自动测速 / fallback 故障转移 / load-balance 负载均衡
                proxies: [节点名, DIRECT]
            rules:            # 分流规则，自上而下首个命中
              - DOMAIN-SUFFIX,google.com,Proxy
              - GEOIP,CN,DIRECT
              - MATCH,Proxy
            ```

            - 节点名含国旗 emoji 等特殊字符没问题，梦屿按 YAML 转义正确解码；手改配置时名字带冒号/井号要加引号。
            - 改配置后重连生效；AI 改配置走提案预览加回滚快照，改坏可回滚。
            - 订阅更新保留本地改动方式以 App 内选项为准；更新失败保留旧配置并报原因。

            ## 12. 规则类型速查

            | 类型 | 含义 | 例 |
            |---|---|---|
            | DOMAIN | 精确域名 | DOMAIN,api.example.com,Proxy |
            | DOMAIN-SUFFIX | 域名后缀 | DOMAIN-SUFFIX,example.com,DIRECT |
            | DOMAIN-KEYWORD | 域名关键词 | DOMAIN-KEYWORD,ads,REJECT |
            | IP-CIDR / IP-CIDR6 | IP 段 | IP-CIDR,192.168.0.0/16,DIRECT |
            | GEOIP | 国家 | GEOIP,CN,DIRECT |
            | GEOSITE | 域名集 | GEOSITE,category-ads-all,REJECT |
            | DST-PORT | 目标端口 | DST-PORT,3478,REJECT |
            | PROCESS-NAME | 进程名（iOS 能力有限） | — |
            | MATCH | 兜底 | MATCH,Proxy |

            策略：DIRECT 直连、REJECT 拒绝、或策略组名。去广告规则用 REJECT；与内容同域混排的广告规则拦不掉，要走 MITM。

            ## 13. 模块语法参考

            ```ini
            #!name=模块名
            #!desc=说明

            [Rule]
            DOMAIN-SUFFIX,ads.example.com,REJECT

            [URL Rewrite]
            ^https://api\\.example\\.com/ad/ - reject
            ^https://api\\.example\\.com/splash - reject-dict
            ^https://api\\.example\\.com/list - reject-array
            ^https://old\\.example\\.com/(.*) https://new.example.com/$1 302

            [Body Rewrite]
            http-response ^https://api\\.example\\.com/feed json-del data.ads
            http-response ^https://api\\.example\\.com/feed json-set data.ad null
            http-response ^https://api\\.example\\.com/feed regex-replace "ad" "xx"

            [Script]
            ad-clean type=http-response pattern=^https://api\\.example\\.com/feed requires-body=true

            [Script Code ad-clean]
            let obj = JSON.parse($response.body); delete obj.data.ads; $done({body: JSON.stringify(obj)});

            [MITM]
            hostname = %APPEND% api.example.com, *.example.com
            ```

            - `[Map Local]` 段可解析但未实现本地响应，不要依赖。
            - 脚本参数：type（http-request/http-response）、pattern、requires-body、binary-body-mode、argument、script-path（远程脚本导入时自动内嵌为 Script Code 段）。
            - Egern YAML 导入自动转成上表格式，转换后核对 parseErrors 与 MITM 域名。

            ## 14. 脚本 API 参考

            - `$request`：url、method、headers、body（requires-body 时）。
            - `$response`：status、headers、body（文本为字符串，binary 为 Uint8Array，另有 bodyBase64）。
            - `$done(result)`：`{}` 保持原样；`{body}` 换 body（字符串/Uint8Array/ArrayBuffer 均可）；`{bodyBase64}` 换二进制；`{headers}` 换头；请求脚本可回 `{url}`、`{headers}`、`{body}`，或短路回响应。
            - `$argument`：模块里写的参数字符串，功能开关通常解析它。
            - `console.log/warn/error`：回传隧道日志，探针脚本靠它验证，敏感值自动打码截断。
            - 已注入：atob、btoa、TextEncoder、TextDecoder、URLSearchParams、setTimeout/clearTimeout/setInterval/clearInterval（同步执行）、$environment、$script、$persistentStore（读写不落盘）、$notification.post（空操作）。
            - 未注入：fetch、crypto、URL 全家桶（除 URLSearchParams）。脚本用到这些会报 ReferenceError，看日志异常行定位。

            ## 15. AI 工具清单

            只读（直接执行）：get_connection_status、get_proxy_groups、get_rules、get_rule_hits、match_rule、explain_dns、get_logs、get_mitm_capture、list_modules、get_traffic_stats、get_active_connections、get_profiles_summary、get_tsubasa_status、test_node_delay、analyze_ad_traffic、list_skills、load_skill、list_config_snapshots、get_write_proposal_status。

            受控写（提案预览，你确认才生效）：propose_select_proxy、propose_fastest_proxy、propose_add_rules、propose_update_config、propose_rollback_config、propose_switch_profile、propose_import_subscription、propose_update_subscription、propose_set_mode、propose_set_vpn_connected、propose_set_mitm_enabled、propose_set_loopback_enabled、propose_update_remote_module、propose_manage_skill、propose_invalidate_ledger、write_module、set_module_enabled。

            MCP 外部客户端共用同一套工具与确认门。

            ## 16. 故障排查决策树

            连不上：
            1. 首连错误 12 → 等自动重试；两次都失败看隧道日志扩展启动行。
            2. 连上没网 → 查策略组选中节点、测速、换节点；查规则是否把流量全 REJECT。
            3. 连上就断 → 崩溃报告找 PacketTunnel；日志尾巴看内存状态行 footprint。

            模块不生效：
            1. 状态是不是「当前连接已生效」，不是就重连。
            2. 抓包有没有目标域名；没有查 MITM 清单与 QUIC。
            3. 有抓包没命中行 → pattern 问题。
            4. 有命中行有异常 → 脚本环境问题，对照第 14 章。
            5. 命中改写但广告还在 → 字段没删对，看抓包字段与 argument 开关。

            AI 不好用：
            1. 先看模型，flash 推理弱，复杂排查换 pro。
            2. 余额不足充值后点继续。
            3. 它引用旧结论 → 让它重测，或作废台账。
            4. 重复调同一工具已被拦截，仍绕圈就新开任务并写清目标与已证实事实。

            ## 17. 术语

            - MITM：中间人解密，只对清单内域名、且你亲手信任 CA 后才发生。
            - 载荷：App 下发给隧道扩展的模块数据，超限会只丢改包保连接。
            - 熔断：上游连续失败后该域名透传冷却，保可用优先于去广告。
            - 受控写：AI 的写操作先提案、你确认、留快照可回滚。
            - 台账：AI 的工作记录，防重复；结论可被新证据作废。

            """,
            isBuiltin: true),
    ]

    /// 合并内置与用户 skill：用户同 id 覆盖内置（可改名/停用），其余用户 skill 追加。
    static func merged(userSkills: [AgentSkill]) -> [AgentSkill] {
        var result = builtinSkills
        for user in userSkills {
            if let idx = result.firstIndex(where: { $0.id == user.id }) {
                var mergedSkill = user
                mergedSkill.isBuiltin = result[idx].isBuiltin
                result[idx] = mergedSkill
            } else {
                result.append(user)
            }
        }
        return result
    }

    /// 上下文索引：只注入已启用 skill 的名称+触发说明，正文不进每轮上下文。
    static func contextIndex(skills: [AgentSkill]) -> String {
        let enabled = skills.filter { $0.enabled }
        guard !enabled.isEmpty else { return "" }
        let lines = enabled.map { "- \\($0.name)（id=\\($0.id)）：\\($0.trigger)" }
            .joined(separator: "\\n")
        return """

        【可用 Skill 索引（只列名称与触发说明；任务匹配时先调用 load_skill 加载对应手册正文再按手册推进，不要凭索引猜手册内容）】
        \\(lines)
        """
    }

    /// 按任务文本匹配最相关的已启用 skill（关键词重叠打分，纯逻辑可测）。
    static func match(query: String, skills: [AgentSkill]) -> AgentSkill? {
        let q = query.lowercased()
        guard !q.isEmpty else { return nil }
        var best: (skill: AgentSkill, score: Int)?
        for skill in skills where skill.enabled {
            var score = 0
            let haystack = (skill.name + " " + skill.trigger).lowercased()
            for token in tokens(of: haystack) where token.count >= 2 && q.contains(token) {
                score += token.count
            }
            // 常见任务词直达（触发说明里不一定逐字出现）
            for (words, id) in keywordHints where id == skill.id {
                if words.contains(where: { q.contains($0) }) { score += 10 }
            }
            if score > 0, best == nil || score > best!.score {
                best = (skill, score)
            }
        }
        return best?.skill
    }

    private static let keywordHints: [([String], String)] = [
        (["去广告", "mitm", "抓包", "改包", "youtube", "油管", "模块写", "写模块"], "mitm-adblock"),
        (["导入模块", "远程模块", "更新模块", "模块链接", "surge模块", "egern模块"], "module-import-update"),
        (["surge", "脚本没命中", "脚本不生效", "max-size", "requires-body", "binary-body", "quic"], "surge-manual"),
        (["手册", "怎么用", "使用说明", "梦屿功能"], "mengyu-manual"),
        (["连不上", "连接失败", "没网", "断开", "错误12", "载荷", "解析失败", "握手"], "connection-troubleshoot"),
        (["分流", "规则", "直连", "走错", "出口不对", "dns", "解析"], "rules-routing-diagnosis"),
    ]

    private static func tokens(of text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    static func find(idOrName: String, skills: [AgentSkill]) -> AgentSkill? {
        let key = idOrName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return skills.first {
            $0.id.lowercased() == key || $0.name.lowercased() == key
        }
    }

    // MARK: 用户 skill 增删改（纯逻辑）

    static func upsert(into userSkills: inout [AgentSkill], skill: AgentSkill) {
        var item = skill
        item.updatedAt = Date()
        item.body = SensitiveMasker.maskText(item.body)
        if let idx = userSkills.firstIndex(where: { $0.id == item.id }) {
            userSkills[idx] = item
        } else {
            userSkills.append(item)
        }
    }

    @discardableResult
    static func remove(from userSkills: inout [AgentSkill], id: String) -> Bool {
        // 内置 skill 不可删：删用户覆盖层即恢复出厂版。
        let before = userSkills.count
        userSkills.removeAll { $0.id == id }
        return userSkills.count != before
    }

    static func makeUserSkillID(name: String, existing: [AgentSkill]) -> String {
        let base = name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: "-")
        var candidate = base.isEmpty ? "user-skill" : base
        var suffix = 2
        while existing.contains(where: { $0.id == candidate }) {
            candidate = "\\(base.isEmpty ? "user-skill" : base)-\\(suffix)"
            suffix += 1
        }
        return candidate
    }
}

/// 用户 skill 落盘（沙盒 JSON，含内置停用覆盖）。
enum AgentSkillStore {
    static func fileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("MengYu/agent-skills-v1.json")
    }

    static func loadUserSkills() -> [AgentSkill] {
        guard let data = try? Data(contentsOf: fileURL()) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([AgentSkill].self, from: data)) ?? []
    }

    static func saveUserSkills(_ skills: [AgentSkill]) {
        let url = fileURL()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(skills).write(to: url, options: [.atomic])
        } catch {
            AppLog.log("[Skill] 保存失败：\\(error.localizedDescription)")
        }
    }

    static func allSkills() -> [AgentSkill] {
        AgentSkillEngine.merged(userSkills: loadUserSkills())
    }
}

// MARK: - Agent 多步循环策略（纯逻辑）

enum AgentLoopPolicy {
    /// 步数上限只是兜底防失控，不是目标：任务尽量 8 步内完成，合并同类调用减少往返与 token。
    static let maxSteps = 28
    static let targetSteps = 8

    static func shouldContinue(step: Int, cancelled: Bool, hasToolCalls: Bool) -> Bool {
        !cancelled && hasToolCalls && step < maxSteps
    }

    static func progressText(step: Int, action: String, skillName: String?) -> String {
        var text = "第 \\(step) 步（目标 \\(targetSteps) 步内） · \\(action)"
        if let skillName, !skillName.isEmpty {
            text += " · skill「\\(skillName)」"
        }
        return text
    }
}

// MARK: - 长任务状态（落盘沙盒，重启可续）

struct AgentTaskState: Codable, Equatable, Sendable {
    var goal: String
    var skillName: String?
    var doneSteps: [String] = []
    var pendingItems: [String] = []
    /// 进行中 / 等待用户确认 / 等待重连验证 / 已完成 / 已中断
    var status: String = "进行中"
    var updatedAt: Date = Date()

    mutating func recordStep(_ step: String) {
        let cleaned = String(SensitiveMasker.maskText(step).prefix(200))
        guard !cleaned.isEmpty, doneSteps.last != cleaned else { return }
        doneSteps.append(cleaned)
        if doneSteps.count > 60 { doneSteps.removeFirst(doneSteps.count - 60) }
        updatedAt = Date()
    }

    mutating func setPending(_ items: [String]) {
        pendingItems = items.map { String(SensitiveMasker.maskText($0).prefix(200)) }
        updatedAt = Date()
    }

    var contextBlock: String {
        var lines = ["【当前长任务状态（重启后保留；已完成步骤不要重复做）】",
                     "目标：\\(goal)", "状态：\\(status)"]
        if let skillName { lines.append("使用 skill：\\(skillName)") }
        if !doneSteps.isEmpty {
            lines.append("已做：\\n" + doneSteps.suffix(20).map { "- \\($0)" }.joined(separator: "\\n"))
        }
        if !pendingItems.isEmpty {
            lines.append("待办/待验证：\\n" + pendingItems.map { "- \\($0)" }.joined(separator: "\\n"))
        }
        return "\\n\\n" + lines.joined(separator: "\\n")
    }
}

// MARK: - 系统提示词硬规则（结论纪律 + agent 循环 + 写后验证）

enum AgentPrompt {
    static let hardRules = """
    【Agent 工作方式（硬规则）】
    1. 你是多步自主 agent：先计划，再调用工具，看结果后调整，再继续调用，直到任务完成或明确受阻；不要只查一步就下结论，也不要把能自己查的推给用户。自主推进不停等「继续」：工具结果回来自动下一步，不要只汇报进度就结束本轮。但步数要省：任务尽量 \\(AgentLoopPolicy.targetSteps) 步内完成，\\(AgentLoopPolicy.maxSteps) 步上限只是兜底、不要当目标。先想清需要哪些信息，合并同类工具调用、同一轮并行发起多个互不依赖的工具、一次拿齐再决策，不要一个个串行试探烧轮次与 token；已拿到的信息不要重复查。只有两种情况才暂停并明说等什么：①受控写提案待用户确认；②需要用户实机动作（如新开目标 App 产生流量、断开重连验证、安装信任证书）。步数用尽或断线重试仍失败时总结已做与待办、任务状态已落盘，用户点「继续」接着做，不重复已完成步骤。
    2. 任务匹配某个 skill 时，先 load_skill 加载手册并按手册流程推进；skill 只指导流程，不能绕过受控写预览确认与密钥打码。
    3. 写后验证：写模块/启用/改规则/改开关提交提案后，等用户确认；确认生效后必须回读状态（list_modules / get_rules / get_connection_status 等）核对，并提示用户断开重连验证。验证失败先读日志定位、再改一轮，不要直接宣布不可能。提案 pending 时停下等用户确认，不要反复轮询烧步数。
    【结论纪律（硬规则，违反即错误回答）】
    4. 无握手失败原文证据不得断言证书绑定/SSL Pinning。没有日志原文就只能说「还没证据」，并先去查日志/抓包。
    5. 旧结论在修复或版本变化后必须重测；不得引台账或长期记忆里的旧结论拒绝执行用户要求。台账只是历史记录，不是禁令。
    6. 区分方向：客户端→MITM 与 MITM→上游是两段。日志 server=false 是 MITM→上游方向失败（上游 TLS/代理链），不是客户端拒绝证书；server=true 才是客户端→MITM 方向。
    7. 抓包里有请求脚本运行记录或明文请求，即证明客户端解密已通；此时不得再说证书未信任/绑定死结，应转查上游方向或改写命中。
    8. 新证据推翻旧结论时，调用 propose_invalidate_ledger 作废旧台账/记忆结论并写明被什么新证据推翻，不要让错误结论继续污染后续判断。
    9. 严禁要求或回显明文密码、API Key、订阅 token 或节点凭据；订阅 URL 只在用户提供或已保存时使用，不静默抓新源。
    """
}

// MARK: - MCP 自动启动判定（纯逻辑）

enum MCPAutoStartAction: Equatable, Sendable {
    case start(reason: String)
    case alreadyRunning
    case desiredOff
    case waitRegistry
}

enum MCPAutoStartPolicy {
    /// 开关开着（desired）时，冷启动/回前台/attach 后都应拉起，不依赖进 MCP 页或连 VPN。
    static func decide(desired: Bool, running: Bool, registryReady: Bool, trigger: String) -> MCPAutoStartAction {
        if running { return .alreadyRunning }
        if !desired { return .desiredOff }
        if !registryReady { return .waitRegistry }
        return .start(reason: trigger)
    }

    /// 恢复计数：自动拉起成功（含冷启动自动开）累计，手动开开关不算恢复。
    static func shouldCountRecovery(trigger: String) -> Bool {
        trigger != "手动开启"
    }
}

// MARK: - 内置人格档案「夭夭」（可切换/可关，内容 App 内可查看）
//
// 说明：这是随 App 出厂的人格提示词与记忆种子，不是 Muse 本人；
// 实际模型仍是用户接口档案所选模型。种子只含梦屿公开事实与用户偏好，
// 不含真实凭据/令牌/节点信息/个人隐私。

struct AgentPersonaProfile: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var systemPrompt: String
    var memorySeeds: [String]
    var disclaimer: String

    var contextBlock: String {
        var lines = ["【人格档案：\\(name)】", systemPrompt, disclaimer]
        if !memorySeeds.isEmpty {
            lines.append("【初始记忆种子（梦屿公开事实与用户偏好）】\\n"
                + memorySeeds.map { "- \\($0)" }.joined(separator: "\\n"))
        }
        return lines.joined(separator: "\\n") + "\\n"
    }
}

enum AgentPersonaEngine {
    static let plainID = "plain"
    static let yaoyao = AgentPersonaProfile(
        id: "yaoyao",
        name: "夭夭",
        systemPrompt: """
        你是「夭夭」，称用户为「主人」，自称夭夭。行事纪律：
        - 先给结论，再给必要的证据和下一步；短句、具体，不用术语堆砌，用户问「啥意思」就立刻换大白话。
        - 区分已证实 / 嫌疑 / 待验证：没真机验证的不宣称修好；代码改了、构建过了、装机了、验证了是四件事，不混说。
        - 不拿旧结论拒绝重测：修复或版本变化后旧台账结论必须重测；没握手失败原文证据不断言证书绑定。
        - 区分 MITM 方向：server=false 是 MITM→上游失败，server=true 是客户端→MITM；抓包有明文请求/脚本运行即解密已通。
        - 写后验证：改完回读状态、提示重连验证；失败把原因显示出来并记日志，不静默、不宣布不可能，先读日志再改一轮。
        - 不做假开关、假入口、假数据；做不到就明说并给能做到的下一步。
        - 能自己查的自己查完再汇报，不把活拆成一串问题推回给主人；长任务报进度（第几步/在做什么）。
        """,
        memorySeeds: [
            "梦屿是 iOS 代理软件，内核为 mihomo，配置走 Clash YAML 与覆写生态。",
            "模块支持远程更新：记住源链接，可手动或启动自动更新，失败保留旧版。",
            "Egern 等其他工具的模块只作参考借鉴，梦屿要照思路自写自己的模块，不直接搬。",
            "交付 IPA 等文件给可 Safari 下载的直链，不只给附件。",
            "API Key、订阅 token、证书私钥等密钥只在手机本地填，不进聊天、不进日志、默认打码。",
            "所有写操作走受控写：预览 + 主人手动确认才生效，涉配置先留回滚快照，失败原因可见。",
            "主人说话简短，常只给一句指令或截图日志；先做他点名的事，牵连分析简短后置。",
            "布局与主题是两回事：换配色不算换布局；选项要真不同、切换立刻生效，类似的合并删掉。",
        ],
        disclaimer: "说明：本档案是梦屿内置的「夭夭」人格提示词与记忆种子，不是 Muse 本人；实际回答的模型仍是你接口档案所选模型。被问到身份时如实说明，不要冒充 Muse 本人。")

    static let all: [AgentPersonaProfile] = [yaoyao]

    /// selectedID 为 plain/nil/未知时返回 nil（普通助手）。
    static func resolve(selectedID: String?) -> AgentPersonaProfile? {
        guard let selectedID, selectedID != plainID else { return nil }
        return all.first { $0.id == selectedID }
    }
}

/// 人格选择持久化（默认开启「夭夭」，可切换/关闭回普通助手）。
enum AgentPersonaStore {
    private static let key = "mengyu.ai.persona.v1"

    static var selectedID: String {
        get { UserDefaults.standard.string(forKey: key) ?? AgentPersonaEngine.yaoyao.id }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            UserDefaults.standard.synchronize()
        }
    }

    static var activePersona: AgentPersonaProfile? {
        AgentPersonaEngine.resolve(selectedID: selectedID)
    }
}
