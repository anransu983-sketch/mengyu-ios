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
^https://api\.example\.com/ad/ - reject
^https://api\.example\.com/splash - reject-dict
^https://api\.example\.com/list - reject-array
^https://old\.example\.com/(.*) https://new.example.com/$1 302

[Body Rewrite]
http-response ^https://api\.example\.com/feed json-del data.ads
http-response ^https://api\.example\.com/feed json-set data.ad null
http-response ^https://api\.example\.com/feed regex-replace "ad" "xx"

[Script]
ad-clean type=http-response pattern=^https://api\.example\.com/feed requires-body=true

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
