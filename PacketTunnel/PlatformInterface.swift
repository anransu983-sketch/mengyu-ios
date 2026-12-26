import Darwin
import Foundation
import Network
import NetworkExtension
import Clash

/// mihomo 内核（ProjectClash/Clash bind/clash）的 PlatformInterface 实现。
/// API 依据该仓 bind/clash/platform.go 与 Clash-Client ExtensionProvider 的真实调用方式。
final class PlatformInterface: NSObject, ClashPlatformInterfaceProtocol {
    weak var provider: PacketTunnelProvider?
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.suanran.mengyu.path-monitor")
    private var interfaceListener: (any ClashInterfaceUpdateListenerProtocol)?

    init(provider: PacketTunnelProvider) {
        self.provider = provider
    }

    func writeLog(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        SharedState.appendLog("[core] \(message)")
    }

    func tunFailed(_ reason: String?) {
        let text = reason ?? "unknown"
        SharedState.appendLog("[tunnel] tunFailed: \(text)")
        provider?.cancelTunnelWithError(
            NSError(domain: "MengYu", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "隧道描述符失效：\(text)"]))
    }

    func openTun(_ options: (any ClashTunOptionsProtocol)?,
                 ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let provider else {
            throw NSError(domain: "MengYu", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "provider 已释放"])
        }
        guard let options, let ret0_ else {
            throw NSError(domain: "MengYu", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "OpenTun 参数为空"])
        }
        ret0_.pointee = try provider.openTun(options: options)
    }

    /// 0.1 不做物理接口绑定，出站接口由内核 auto-detect 处理。
    func usePlatformAutoDetectControl() -> Bool { false }

    func autoDetectControl(_ fd: Int32) throws {}

    func startDefaultInterfaceMonitor(
        _ listener: (any ClashInterfaceUpdateListenerProtocol)?
    ) throws {
        interfaceListener = listener
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self, let listener = self.interfaceListener else { return }
            let iface = path.availableInterfaces.first
            listener.updateDefaultInterface(
                iface?.name ?? "",
                interfaceIndex: Int32(iface?.index ?? 0),
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained,
                supportsIPv4: path.supportsIPv4,
                supportsIPv6: path.supportsIPv6
            )
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func closeDefaultInterfaceMonitor(
        _ listener: (any ClashInterfaceUpdateListenerProtocol)?
    ) throws {
        interfaceListener = nil
        pathMonitor.cancel()
    }

    func getInterfaces() throws -> any ClashNetworkInterfaceIteratorProtocol {
        InterfaceIterator(records: Self.enumerateInterfaces())
    }

    func underNetworkExtension() -> Bool { true }

    // MARK: - 接口枚举

    struct InterfaceRecord {
        var name: String
        var index: Int32
        var mtu: Int32
        var flags: Int32
        var addresses: [String]
    }

    private static func enumerateInterfaces() -> [InterfaceRecord] {
        var records: [String: InterfaceRecord] = [:]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let entry = current.pointee
            let name = String(cString: entry.ifa_name)
            var record = records[name] ?? InterfaceRecord(
                name: name,
                index: Int32(if_nametoindex(entry.ifa_name)),
                mtu: 0,
                flags: Int32(entry.ifa_flags),
                addresses: []
            )
            if let addr = entry.ifa_addr {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    record.addresses.append(String(cString: host))
                }
            }
            records[name] = record
            cursor = entry.ifa_next
        }
        return records.values.sorted { $0.name < $1.name }
    }

    final class InterfaceIterator: NSObject, ClashNetworkInterfaceIteratorProtocol {
        private var remaining: ArraySlice<InterfaceRecord>
        private let count: Int32

        init(records: [InterfaceRecord]) {
            remaining = records[...]
            count = Int32(clamping: records.count)
        }

        func len() -> Int32 { count }
        func hasNext() -> Bool { !remaining.isEmpty }

        func next() -> ClashNetworkInterface? {
            guard let record = remaining.popFirst() else { return nil }
            let iface = ClashNetworkInterface()
            iface.name = record.name
            iface.index = record.index
            iface.mtu = record.mtu
            iface.flags = record.flags
            iface.type = 0
            iface.metered = false
            iface.addresses = StringIterator(values: record.addresses)
            return iface
        }
    }

    final class StringIterator: NSObject, ClashStringIteratorProtocol {
        private var remaining: ArraySlice<String>
        private let count: Int32

        init(values: [String]) {
            remaining = values[...]
            count = Int32(clamping: values.count)
        }

        func len() -> Int32 { count }
        func hasNext() -> Bool { !remaining.isEmpty }
        func next() -> String { remaining.popFirst() ?? "" }
    }
}
