# 梦屿 MengYu

iOS 代理 App（暂名），mihomo 内核，借鉴安卓梦盒与 Surge / Egern / Reka 的界面与工具。
0.1 是**验门槛版**：只验证签名权益、隧道起停、内核跑配置、本地回环这四件事能不能通，
不做策略页、模块引擎等后续功能。

## 0.1 功能

- SwiftUI 主 App（iOS 17+）：首页 VPN 开关、当前配置名、内核版本（扩展回写，无假数据）
- 导入：订阅 URL（http 明文订阅已放行 ATS；Clash YAML 或 base64 节点列表，UA 用 clash-verge 口径，
  内容识别不了自动带 flag=clashmeta 重试一次）、粘贴 Clash YAML、
  粘贴节点链接（ss / trojan / vless / vmess / hysteria2 / hysteria / tuic /
  anytls / socks5 / http 转最小 YAML，不支持的链接跳过计数不整单失败，
  复杂传输参数请用 YAML 导入）、
  从文件导入（.yaml / .yml / .txt / .conf / .json，上限 10MB，UTF-8/UTF-16/GB18030，
  配置名取文件名；也可从「文件」App 或其他 App 分享打开，解析失败不覆盖现有配置）。
  base64 容忍多行折行、URL-safe 与缺 padding。导入失败保留错误并可复制脱敏诊断。
  配置主存储在主 App 沙盒，连接时经 providerConfiguration 传给隧道扩展，
  App Group 权益缺失不阻断导入与连接（小组件/共享日志降级）
- PacketTunnel 扩展内运行 mihomo 内核，跑用户配置
- 本地回环：HTTP `127.0.0.1:3080`、SOCKS5 `127.0.0.1:3090` 入站（只绑本机），
  回流地址 `10.7.0.1` 路由进隧道，系统 HTTP/HTTPS 代理（NEProxySettings）指向本地入站
- WidgetKit 小组件（小/中）：连接状态 + 当前配置，点按打开 App
- 日志页：App 日志（沙盒持久化，导入每一步都记，订阅只记 host）与隧道日志分段显示，可复制/导出/清空；导入成功主页横幅、失败弹窗，不靠小字

## 架构

```
MengYu.app (SwiftUI)
 ├─ PacketTunnel.appex   NEPacketTunnelProvider + mihomo 内核 (Clash.xcframework)
 │    ├─ PlatformInterface   内核回调：OpenTun / 日志 / 接口监控 / 接口枚举
 │    ├─ ConfigInjector      用户 YAML 之上注入 tun / 本地入站 / DNS 兜底
 │    └─ Vendor/ClashAdapter/PacketFlowBridge.swift
 │         packetFlow <-> 内核 fd 转发（Clash-Adapter 源码，GPL-3，随仓保留许可证）
 └─ MengYuWidget.appex   WidgetKit 小组件
Shared/SharedState.swift  App Group (group.com.suanran.mengyu) 共享配置/状态/日志
```

Bundle ID：主 App `com.suanran.mengyu`、隧道 `com.suanran.mengyu.tunnel`、
小组件 `com.suanran.mengyu.widget`。

### 内核来源

- 内核：[ProjectClash/Clash](https://github.com/ProjectClash/Clash)（mihomo 派生，
  gomobile 出 `Clash.xcframework`，GPL-3）。固定版本 `v1.19.35-clash.2`
  （mihomo v1.19.35），`scripts/fetch-core.sh` 下载 release 并校验 SHA256
  （`c8d61563…dc61`，与 release 资产 digest 一致）。
- API 依据该仓 `bind/clash` 源码（`Setup(SetupOptions)`、`NewService(PlatformInterface)`、
  `BoxService.Start/Close/Status`、`TunOptions` 迭代器）与
  [Clash-Client](https://github.com/ProjectClash/Clash-Client) 扩展的真实调用方式核对。
- 数据包桥：[Clash-Adapter](https://github.com/ProjectClash/Clash-Adapter)
  `PacketFlowBridge.swift`（其类型为 internal，官方说明要求拷入扩展 target 一起编译），
  固定提交 `130d9ce`，GPL-3 许可证随文件放在同目录。
- 静态框架不嵌入（Do Not Embed），扩展链接 `libresolv`（上游 README 要求）。

### 本地回环原理

1. 配置注入把内核入站钉死为 `port: 3080` / `socks-port: 3090`、
   `allow-lan: false`、`bind-address: 127.0.0.1`，用户配置同名顶层键被剔除。
2. 隧道网络设置里 `NEProxySettings` 把系统 HTTP/HTTPS 代理指向 `127.0.0.1:3080`，
   其余流量走 tun；两条路最后都进内核规则。
3. `10.7.0.1/32` 加入 IPv4 includedRoutes，配置同时注入
   `tun.loopback-address: [10.7.0.1]`，供 BariStore 等回环安装场景探测。
   注意：上游 iOS 客户端默认不下发 loopback 路由，内核在 iOS profile 下对
   loopback-address 的处理未经真机验证，这条是 0.1 的重点验证项之一。

## 构建

CI（`.github/workflows/build.yml`，workflow_dispatch，macos-15）：
下载校验内核 SDK → XcodeGen 生成工程 → 未签名构建 → 打包 unsigned IPA 上传 artifact。
**本仓全程私有构建，workflow 不含任何转公开步骤。**

本地（需 Mac）：

```sh
sh scripts/fetch-core.sh
brew install xcodegen
xcodegen generate
open MengYu.xcodeproj
```

## 签名要求（0.1 第一道门槛）

主 App 与 PacketTunnel 扩展的描述文件**都必须**含
`com.apple.developer.networking.networkextension` = `packet-tunnel-provider`，
且含 App Group `group.com.suanran.mengyu`。缺 packet-tunnel-provider 时
App 能装、VPN 起不来（报 permission denied 一类错误）。免费 Apple ID 签名不给此权益；
UDID 证书是否包含，装上 0.1 点开关即可验证。签名在本地工具完成，证书私钥不要进仓库/聊天。

## 真机验证清单（0.1）

1. 签装后打开 App，导入一个订阅或节点，点开关能弹出 VPN 添加确认并连上
   （验证证书含 packet-tunnel-provider）。
2. 连上后打开网页/测速，流量确实过节点（查出口 IP）。
3. 日志页能看到 `[core]` 内核日志与 `OpenTun 完成`。
4. 本地回环：同一 Wi-Fi 下无法从外部连（只绑 127.0.0.1 属预期）；
   在手机上用支持填代理的 App 填 `127.0.0.1:3080` 能通。
5. `10.7.0.1` 回流：BariStore 回环检查能通过（重点未验证项，见上）。
6. 小组件显示已连接/未连接与配置名，开关后状态跟随刷新。
7. 断开后系统代理被撤销、网络恢复直连。

## 已知未验证项

- 本机无 Swift/Xcode 工具链，代码只做了语法与结构自查，**未经编译验证**；
  gomobile 生成的 Swift 接口名按上游客户端源码核对，仍可能有出入，CI 首跑见分晓。
- 内核静态框架直接链接扩展（未用上游的共享动态框架封装），若出现符号缺失，
  备选是照上游加 force_load 包装 target。
- 扩展内存上限（约 50MB 级）：已给内核 `memoryLimit` 40MB，大规则集订阅可能被杀，
  0.1 先用中小配置验证。
- IPv6 在注入配置里关闭（`ipv6: false`），后续版本再开。
- 节点链接转换只覆盖 ss/trojan/vless/vmess 常见字段；hysteria2/tuic 等请用 YAML 导入。

## 路线图

- 0.2：策略组/节点列表与测速、规则与连接列表、DNS 设置、分析页（流量/主机名/规则命中）
- 0.3：模块引擎第一批（Surge .sgmodule / Loon .lpx / Egern 模块：规则注入、重写、
  Map Local、MITM、JS 脚本兼容层）+ **去广告**（一键注入去广告规则集 REJECT +
  净化模块预设，开关即时生效可回滚；订阅导入过滤节点名广告/无效节点，可开关保留原文对照）
- 0.4：tsubasa 节点全链路（旁路 SOCKS5，私人使用，见 LICENSE 说明）、梦盒覆写/面板、
  小组件定制
- **一键建节点**（后续版本）：App 内填 VPS SSH（凭据只存手机本地、不进聊天/仓库），
  一键在服务器装好节点服务并生成节点链接自动导入本 App。默认组合待定
  （候选 Hysteria2 + VLESS Reality + SS2022，可单选），含端口放行提示、
  证书/自签处理、卸载与重装、建后测速；脚本可查看原文再执行，不盲跑。

## 许可证

见 [LICENSE](LICENSE)：内核与桥接代码 GPL-3；tsubasa 后续接入为私人使用边界，
0.1 不含任何 tsubasa 代码。仓库内无真实节点、订阅、令牌或证书，示例均为占位。
