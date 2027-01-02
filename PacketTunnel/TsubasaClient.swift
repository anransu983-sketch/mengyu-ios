import CommonCrypto
import CryptoKit
import Darwin
import Foundation

// MARK: - Tsubasa Wire Protocol v2 原生 Swift 客户端（运行于 PacketTunnel 旁路，零 64 MiB Argon2id 分配）
//
// 协议参考：AFK-in-RL/tsubasa PROTOCOL.md (Wire Protocol v2)
// - 握手：X25519 + 预派生 PSK (HKDF-SHA256) + AES-256-GCM，协商 capStreams | capDatagrams
// - 混淆：AES-256-CTR packetMask（obfs=none / obfs=tls 伪 TLS 记录头）
// - 流复用：0x0F STREAM 帧，支持 TCP 流（frameOpen / frameData / 乱序重组 / 流量控制 / 可靠重传）与
//   UDP 数据报（frameDatagram），带 frameTally 确认与 15s 保活心跳。

enum TsubasaClientError: LocalizedError {
    case missingPSK
    case noReachableEndpoint
    case handshakeFailed(String)
    case sessionClosed
    case streamReset
    case timeout
    case socketError(String)

    var errorDescription: String? {
        switch self {
        case .missingPSK: return "Tsubasa 缺少预派生 PSK"
        case .noReachableEndpoint: return "Tsubasa 无可达服务端地址"
        case .handshakeFailed(let msg): return "Tsubasa 握手失败：\(msg)"
        case .sessionClosed: return "Tsubasa 会话已关闭"
        case .streamReset: return "Tsubasa 流被对端重置"
        case .timeout: return "Tsubasa 操作超时"
        case .socketError(let msg): return "Tsubasa 套接字错误：\(msg)"
        }
    }
}

// MARK: - 变长整数与线格式编解码（纯函数，可供自测直接调用）

enum TsubasaWire {
    static let wireVersion: UInt8 = 2
    static let capStreams: UInt64 = 1 << 3
    static let capDatagrams: UInt64 = 1 << 4
    static let capCarried: UInt64 = 1 << 5
    static let clientCaps: UInt64 = capStreams | capDatagrams

    static let frameData: UInt8 = 1
    static let frameLimit: UInt8 = 3
    static let frameReset: UInt8 = 4
    static let frameOpen: UInt8 = 5
    static let framePing: UInt8 = 6
    static let frameRepair: UInt8 = 7
    static let frameAckFrequency: UInt8 = 9
    static let frameDatagram: UInt8 = 10
    static let frameMember: UInt8 = 11
    static let frameTally: UInt8 = 13
    static let frameWindows: UInt8 = 14
    static let frameGone: UInt8 = 15

    struct AckReport: Equatable, Sendable {
        var largest: UInt64
        var settled: UInt64
        var next: UInt64
        var more: Bool = false
    }

    struct StreamFrame: Equatable, Sendable {
        var kind: UInt8
        var id: UInt64 = 0
        var offset: UInt64 = 0
        var value: UInt64 = 0
        var data: Data = Data()
        var fin: Bool = false
        var tally: AckReport?
    }

    struct ParsedStreamPacket: Equatable, Sendable {
        var pn: UInt64
        var back: UInt64
        var frames: [StreamFrame]
    }

    static func appendUvarint(_ value: UInt64, to dst: inout Data) {
        var v = value
        while v >= 0x80 {
            dst.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        dst.append(UInt8(v))
    }

    static func readUvarint(_ data: Data, cursor: inout Int) -> UInt64? {
        var x: UInt64 = 0
        var s: UInt64 = 0
        var i = 0
        while cursor < data.count {
            let b = data[data.startIndex + cursor]
            cursor += 1
            if i == 9 && b > 1 { return nil }
            if b < 0x80 {
                return x | (UInt64(b) << s)
            }
            x |= UInt64(b & 0x7F) << s
            s += 7
            i += 1
        }
        return nil
    }

    static func encodeStreamFrame(_ f: StreamFrame) -> Data {
        var out = Data()
        out.append(f.kind)
        switch f.kind {
        case frameData:
            out.append(f.fin ? 1 : 0)
            appendUvarint(f.id, to: &out)
            appendUvarint(f.offset, to: &out)
            appendUvarint(UInt64(f.data.count), to: &out)
            out.append(f.data)
        case frameLimit, frameWindows:
            appendUvarint(f.id, to: &out)
            appendUvarint(f.value, to: &out)
        case frameReset:
            appendUvarint(f.id, to: &out)
            out.append(UInt8(truncatingIfNeeded: f.value))
        case frameOpen:
            appendUvarint(f.id, to: &out)
            let capped = f.data.prefix(255)
            out.append(UInt8(capped.count))
            out.append(capped)
        case framePing, frameGone:
            break
        case frameDatagram:
            appendUvarint(f.id, to: &out)
            appendUvarint(UInt64(f.data.count), to: &out)
            out.append(f.data)
        case frameAckFrequency:
            appendUvarint(f.id, to: &out)
            appendUvarint(f.value, to: &out)
            appendUvarint(f.offset, to: &out)
        case frameTally:
            if let t = f.tally {
                let behindSettled: UInt64
                if t.settled == 0 {
                    behindSettled = t.largest < UInt64.max ? t.largest + 1 : UInt64.max
                } else if t.largest >= t.settled - 1 {
                    behindSettled = t.largest - (t.settled - 1)
                } else {
                    behindSettled = 0
                }
                let behindNext: UInt64
                if t.next == 0 {
                    behindNext = t.largest < UInt64.max ? t.largest + 1 : UInt64.max
                } else if t.largest >= t.next - 1 {
                    behindNext = t.largest - (t.next - 1)
                } else {
                    behindNext = 0
                }
                appendUvarint(t.largest, to: &out)
                appendUvarint(behindSettled, to: &out)
                appendUvarint(behindNext, to: &out)
                appendUvarint(t.more ? 1 : 0, to: &out)
            }
        default:
            break
        }
        return out
    }

    static func encodePureAckPacket(_ ack: AckReport) -> Data {
        let report = encodeStreamFrame(StreamFrame(kind: frameTally, tally: ack))
        var out = Data([0x00])
        appendUvarint(UInt64(report.count), to: &out)
        out.append(report)
        return out
    }

    static func encodeDataPacket(pn: UInt64, back: UInt64 = 0, frames: [StreamFrame]) -> Data {
        var out = Data()
        appendUvarint(pn, to: &out)
        appendUvarint(back, to: &out)
        for f in frames {
            out.append(encodeStreamFrame(f))
        }
        return out
    }

    static func parseStreamPacket(_ packet: Data) -> ParsedStreamPacket? {
        guard !packet.isEmpty else { return nil }
        var cursor = 0
        var frames: [StreamFrame] = []

        if packet[packet.startIndex] == 0 {
            cursor = 1
            guard let repLen = readUvarint(packet, cursor: &cursor),
                  repLen > 0,
                  repLen <= UInt64(packet.count - cursor) else {
                return nil
            }
            let repCount = Int(repLen)
            let reportSlice = Data(packet[(packet.startIndex + cursor)..<(packet.startIndex + cursor + repCount)])
            cursor += repCount
            guard let repFrames = parseFrames(reportSlice, reportOnly: true) else { return nil }
            frames.append(contentsOf: repFrames)
            if cursor >= packet.count {
                return ParsedStreamPacket(pn: 0, back: 0, frames: frames)
            }
        }

        guard let pn = readUvarint(packet, cursor: &cursor),
              let back = readUvarint(packet, cursor: &cursor),
              pn > 0, back <= pn else {
            return nil
        }
        let rest = Data(packet[(packet.startIndex + cursor)...])
        guard let bodyFrames = parseFrames(rest, reportOnly: false) else { return nil }
        frames.append(contentsOf: bodyFrames)
        return ParsedStreamPacket(pn: pn, back: back, frames: frames)
    }

    private static func parseFrames(_ data: Data, reportOnly: Bool) -> [StreamFrame]? {
        var cursor = 0
        var out: [StreamFrame] = []
        while cursor < data.count {
            if out.count >= 64 { return nil }
            let kind = data[data.startIndex + cursor]
            cursor += 1
            let isReportFrame = (kind == frameTally || kind == frameGone)
            if reportOnly != isReportFrame { return nil }

            switch kind {
            case frameData:
                guard cursor < data.count else { return nil }
                let flags = data[data.startIndex + cursor]
                cursor += 1
                guard flags <= 1,
                      let id = readUvarint(data, cursor: &cursor),
                      let offset = readUvarint(data, cursor: &cursor),
                      let len = readUvarint(data, cursor: &cursor),
                      len <= UInt64(data.count - cursor) else { return nil }
                let payloadLen = Int(len)
                let payload = Data(data[(data.startIndex + cursor)..<(data.startIndex + cursor + payloadLen)])
                cursor += payloadLen
                out.append(StreamFrame(kind: kind, id: id, offset: offset, data: payload, fin: flags == 1))

            case frameLimit, frameWindows:
                guard let id = readUvarint(data, cursor: &cursor),
                      let val = readUvarint(data, cursor: &cursor) else { return nil }
                out.append(StreamFrame(kind: kind, id: id, value: val))

            case frameReset:
                guard let id = readUvarint(data, cursor: &cursor),
                      cursor < data.count else { return nil }
                let code = data[data.startIndex + cursor]
                cursor += 1
                out.append(StreamFrame(kind: kind, id: id, value: UInt64(code)))

            case frameOpen:
                guard let id = readUvarint(data, cursor: &cursor),
                      cursor < data.count else { return nil }
                let len = Int(data[data.startIndex + cursor])
                cursor += 1
                guard len <= data.count - cursor else { return nil }
                let addr = Data(data[(data.startIndex + cursor)..<(data.startIndex + cursor + len)])
                cursor += len
                out.append(StreamFrame(kind: kind, id: id, data: addr))

            case framePing, frameGone:
                out.append(StreamFrame(kind: kind))

            case frameDatagram:
                guard let id = readUvarint(data, cursor: &cursor),
                      let len = readUvarint(data, cursor: &cursor),
                      len <= UInt64(data.count - cursor) else { return nil }
                let payloadLen = Int(len)
                let payload = Data(data[(data.startIndex + cursor)..<(data.startIndex + cursor + payloadLen)])
                cursor += payloadLen
                out.append(StreamFrame(kind: kind, id: id, data: payload))

            case frameAckFrequency:
                guard let seq = readUvarint(data, cursor: &cursor),
                      let every = readUvarint(data, cursor: &cursor),
                      let delay = readUvarint(data, cursor: &cursor) else { return nil }
                out.append(StreamFrame(kind: kind, id: seq, offset: delay, value: every))

            case frameMember:
                guard let stripe = readUvarint(data, cursor: &cursor),
                      let index = readUvarint(data, cursor: &cursor) else { return nil }
                out.append(StreamFrame(kind: kind, id: stripe, offset: index))

            case frameRepair:
                guard let stripe = readUvarint(data, cursor: &cursor),
                      let k = readUvarint(data, cursor: &cursor),
                      let e = readUvarint(data, cursor: &cursor),
                      4 <= data.count - cursor else { return nil }
                cursor += 4 // seed
                guard let len = readUvarint(data, cursor: &cursor),
                      len <= UInt64(data.count - cursor) else { return nil }
                cursor += Int(len)
                out.append(StreamFrame(kind: kind, id: stripe, offset: k, value: e))

            case frameTally:
                guard let top = readUvarint(data, cursor: &cursor),
                      let behindFloor = readUvarint(data, cursor: &cursor),
                      let behindNext = readUvarint(data, cursor: &cursor),
                      let stripeBits = readUvarint(data, cursor: &cursor) else { return nil }
                let stripesCountU64 = stripeBits >> 1
                if stripesCountU64 > 256 { return nil }
                let stripesCount = Int(stripesCountU64)
                for _ in 0..<stripesCount {
                    guard readUvarint(data, cursor: &cursor) != nil,
                          let st = readUvarint(data, cursor: &cursor) else { return nil }
                    if st != 0 {
                        guard readUvarint(data, cursor: &cursor) != nil else { return nil }
                    }
                }
                let settled: UInt64
                if behindFloor == 0 {
                    settled = top < UInt64.max ? top + 1 : UInt64.max
                } else if top >= behindFloor - 1 {
                    settled = top - (behindFloor - 1)
                } else {
                    settled = 0
                }
                let next: UInt64
                if behindNext == 0 {
                    next = top < UInt64.max ? top + 1 : UInt64.max
                } else if top >= behindNext - 1 {
                    next = top - (behindNext - 1)
                } else {
                    next = 0
                }
                out.append(StreamFrame(
                    kind: kind,
                    tally: AckReport(largest: top, settled: settled, next: next, more: (stripeBits & 1) != 0)
                ))

            default:
                return nil
            }
        }
        return out
    }
}

// MARK: - AES-256-CTR 混淆掩码与会话密钥（支持纯函数加解密自测）

struct TsubasaPacketMask: Sendable {
    let key: Data?
    let tlsPrefix: Bool

    init(psk: Data, enabled: Bool, prefix: String) {
        if enabled {
            var input = Data("tsubasa-obfs-v1\0".utf8)
            input.append(psk)
            self.key = Data(SHA256.hash(data: input))
            self.tlsPrefix = (prefix.lowercased() == "tls")
        } else {
            self.key = nil
            self.tlsPrefix = false
        }
    }

    func wrap(_ packet: Data) -> Data {
        guard let key else { return packet }
        var buf = Data(count: 17 + packet.count)
        var headerBytes = [UInt8](repeating: 0, count: 17)
        for i in 0..<17 { headerBytes[i] = UInt8.random(in: 0...255) }
        if tlsPrefix {
            let recordLen = UInt16(truncatingIfNeeded: buf.count - 5)
            headerBytes[0] = 0x17
            headerBytes[1] = 0x03
            headerBytes[2] = 0x03
            headerBytes[3] = UInt8(recordLen >> 8)
            headerBytes[4] = UInt8(recordLen & 0xFF)
        }
        buf.replaceSubrange(0..<17, with: headerBytes)
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<12 { iv[i] = headerBytes[5 + i] }
        let encrypted = Self.aes256CTR(data: packet, key: key, iv: iv)
        buf.replaceSubrange(17..<(17 + packet.count), with: encrypted)
        return buf
    }

    func unwrap(_ buf: Data) -> Data? {
        guard let key else { return buf }
        guard buf.count >= 17 else { return nil }
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<12 { iv[i] = buf[buf.startIndex + 5 + i] }
        let cipher = Data(buf[(buf.startIndex + 17)...])
        return Self.aes256CTR(data: cipher, key: key, iv: iv)
    }

    private static func aes256CTR(data: Data, key: Data, iv: [UInt8]) -> Data {
        guard !data.isEmpty, key.count == 32, iv.count == 16 else { return data }
        var out = Data(count: data.count)
        var moved = 0
        var cryptor: CCCryptorRef?
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    32,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard status == kCCSuccess, let cryptor else { return data }
        defer { CCCryptorRelease(cryptor) }
        let updateStatus = data.withUnsafeBytes { inPtr in
            out.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    inPtr.count,
                    outPtr.baseAddress,
                    outPtr.count,
                    &moved
                )
            }
        }
        return updateStatus == kCCSuccess ? out.prefix(moved) : data
    }
}

final class TsubasaSessionKeys: @unchecked Sendable {
    let sessionID: UInt32
    let caps: UInt64
    let datagramsSupported: Bool
    let mask: TsubasaPacketMask
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let lock = NSLock()
    private var nextCounter: [UInt64] = Array(repeating: 0, count: 16)
    private var maxRecvCounter: [UInt64] = Array(repeating: 0, count: 16)
    private var recvBitmap: [UInt64] = Array(repeating: 0, count: 16)
    private var recvInit: [Bool] = Array(repeating: false, count: 16)

    init(
        sessionID: UInt32,
        caps: UInt64,
        mask: TsubasaPacketMask,
        sendKey: SymmetricKey,
        recvKey: SymmetricKey
    ) {
        self.sessionID = sessionID
        self.caps = caps
        self.datagramsSupported = (caps & TsubasaWire.capDatagrams) != 0
        self.mask = mask
        self.sendKey = sendKey
        self.recvKey = recvKey
    }

    func seal(path: UInt8 = 0, frame: Data) throws -> Data {
        let p = Int(path)
        guard p < 16, !frame.isEmpty else { throw TsubasaClientError.sessionClosed }
        let num: UInt64 = lock.withLock {
            let v = nextCounter[p]
            nextCounter[p] = v + 1
            return v
        }
        let counter = (UInt64(path) << 56) | num
        var header = Data(capacity: 12)
        var sidBE = sessionID.bigEndian
        var cntBE = counter.bigEndian
        withUnsafeBytes(of: &sidBE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &cntBE) { header.append(contentsOf: $0) }

        var nonceBytes = Data(count: 12)
        nonceBytes.replaceSubrange(4..<12, with: header[4..<12])
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let sealed = try AES.GCM.seal(frame, using: sendKey, nonce: nonce, authenticating: header)
        var raw = Data(capacity: 12 + sealed.ciphertext.count + 16)
        raw.append(header)
        raw.append(sealed.ciphertext)
        raw.append(sealed.tag)
        return mask.wrap(raw)
    }

    func open(_ incoming: Data) -> (path: UInt8, counter: UInt64, frame: Data)? {
        guard let unwrapped = mask.unwrap(incoming), unwrapped.count >= 12 + 1 + 16 else { return nil }
        let packet = Data(unwrapped)
        let sid = packet.withUnsafeBytes { raw -> UInt32 in
            let p = raw.bindMemory(to: UInt8.self)
            return (UInt32(p[0]) << 24) | (UInt32(p[1]) << 16) | (UInt32(p[2]) << 8) | UInt32(p[3])
        }
        guard sid == sessionID else { return nil }
        let counter = packet.withUnsafeBytes { raw -> UInt64 in
            let p = raw.bindMemory(to: UInt8.self)
            var v: UInt64 = 0
            for i in 4..<12 { v = (v << 8) | UInt64(p[i]) }
            return v
        }
        let path = UInt8((counter >> 56) & 0x7F)
        guard Int(path) < 16 else { return nil }
        let seq = counter & ((UInt64(1) << 56) - 1)

        let header = packet.prefix(12)
        var nonceBytes = Data(count: 12)
        nonceBytes.replaceSubrange(4..<12, with: header[4..<12])
        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes) else { return nil }
        let ctEnd = packet.count - 16
        let ct = packet[12..<ctEnd]
        let tag = packet[ctEnd...]
        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let frame = try? AES.GCM.open(box, using: recvKey, authenticating: header),
              !frame.isEmpty else {
            return nil
        }

        // 滑动 64 包防重放窗口
        let validSeq: Bool = lock.withLock {
            let idx = Int(path)
            if !recvInit[idx] {
                recvInit[idx] = true
                maxRecvCounter[idx] = seq
                recvBitmap[idx] = 1
                return true
            }
            let top = maxRecvCounter[idx]
            if seq > top {
                let shift = seq - top
                recvBitmap[idx] = shift >= 64 ? 1 : ((recvBitmap[idx] << shift) | 1)
                maxRecvCounter[idx] = seq
                return true
            }
            let diff = top - seq
            if diff >= 64 { return false }
            let bit: UInt64 = 1 << diff
            if (recvBitmap[idx] & bit) != 0 { return false }
            recvBitmap[idx] |= bit
            return true
        }
        guard validSeq else { return nil }
        return (path, counter, frame)
    }

    // MARK: - 握手包编解码

    static func expandKey(prk: Data, label: String, transcript: Data) -> SymmetricKey {
        var info = Data(label.utf8)
        info.append(transcript)
        return HKDF<SHA256>.expand(
            pseudoRandomKey: SymmetricKey(data: prk),
            info: info,
            outputByteCount: 32
        )
    }

    static func makeInitPacket(
        psk: Data,
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey,
        caps: UInt64 = TsubasaWire.clientCaps,
        timestamp: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let pub = ephemeralKey.publicKey.rawRepresentation
        let key = expandKey(prk: psk, label: "tsubasa-handshake-v1|", transcript: pub)
        let size = Int.random(in: 128...280)
        var nonceBytes = Data(count: 12)
        for i in 0..<12 { nonceBytes[i] = UInt8.random(in: 0...255) }
        let nonce = try AES.GCM.Nonce(data: nonceBytes)

        var body = Data(count: size - 48 - 16)
        var tsBE = timestamp.bigEndian
        withUnsafeBytes(of: &tsBE) { body.replaceSubrange(0..<8, with: $0) }
        body.replaceSubrange(8..<14, with: [1, 2, TsubasaWire.wireVersion, TsubasaWire.wireVersion, 2, 8])
        var capsLE = caps.littleEndian
        withUnsafeBytes(of: &capsLE) { body.replaceSubrange(14..<22, with: $0) }

        let sealed = try AES.GCM.seal(body, using: key, nonce: nonce, authenticating: pub)
        var packet = Data(count: 4)
        packet.append(pub)
        packet.append(nonceBytes)
        packet.append(sealed.ciphertext)
        packet.append(sealed.tag)
        return packet
    }

    static func acceptResponsePacket(
        psk: Data,
        attempts: [Curve25519.KeyAgreement.PrivateKey],
        packet rawPacket: Data,
        offeredCaps: UInt64 = TsubasaWire.clientCaps,
        mask: TsubasaPacketMask,
        nowUnix: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> TsubasaSessionKeys? {
        let packet = Data(rawPacket)
        guard packet.count >= 128 else { return nil }
        let ephSBytes = packet.prefix(32)
        let nonceBytes = packet[32..<44]
        let ctEnd = packet.count - 16
        guard ctEnd > 44 else { return nil }
        let ct = packet[44..<ctEnd]
        let tag = packet[ctEnd...]
        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag) else {
            return nil
        }

        for key in attempts {
            var transcript = Data(key.publicKey.rawRepresentation)
            transcript.append(ephSBytes)
            let aeadKey = expandKey(prk: psk, label: "tsubasa-handshake-v1|", transcript: transcript)
            guard let body = try? AES.GCM.open(box, using: aeadKey, authenticating: ephSBytes) else {
                continue
            }
            guard body.count >= 12 else {
                throw TsubasaClientError.handshakeFailed("响应体过短")
            }
            let ts = body.withUnsafeBytes { raw -> Int64 in
                let p = raw.bindMemory(to: UInt8.self)
                var v: UInt64 = 0
                for i in 0..<8 { v = (v << 8) | UInt64(p[i]) }
                return Int64(bitPattern: v)
            }
            if ts < nowUnix - 120 || ts > nowUnix + 120 {
                throw TsubasaClientError.handshakeFailed("时间戳偏差过大（\(ts)）")
            }
            let sid = body.withUnsafeBytes { raw -> UInt32 in
                let p = raw.bindMemory(to: UInt8.self)
                return (UInt32(p[8]) << 24) | (UInt32(p[9]) << 16) | (UInt32(p[10]) << 8) | UInt32(p[11])
            }
            var versions: [UInt8] = []
            var serverCaps: UInt64 = 0
            var pos = 12
            while pos + 2 <= body.count {
                let fTag = body[body.startIndex + pos]
                let fLen = Int(body[body.startIndex + pos + 1])
                if fTag == 0 { break }
                pos += 2
                guard pos + fLen <= body.count else { break }
                let val = body[(body.startIndex + pos)..<(body.startIndex + pos + fLen)]
                if fTag == 1 {
                    versions = Array(val)
                } else if fTag == 2 {
                    var rawCaps: UInt64 = 0
                    for (idx, b) in val.prefix(8).enumerated() {
                        rawCaps |= UInt64(b) << UInt64(idx * 8)
                    }
                    serverCaps = rawCaps
                }
                pos += fLen
            }
            if sid == 0 && versions.count == 2 {
                throw TsubasaClientError.handshakeFailed("服务端协议版本不兼容（\(versions[0])-\(versions[1])，需要 v2）")
            }
            guard sid != 0, versions == [TsubasaWire.wireVersion] else {
                throw TsubasaClientError.handshakeFailed("无效会话 ID 或协议版本")
            }
            let negotiated = serverCaps & offeredCaps
            if (offeredCaps & TsubasaWire.capStreams) != 0 && (negotiated & TsubasaWire.capStreams) == 0 {
                throw TsubasaClientError.handshakeFailed("服务端未开启 streams（需使用 tsubasa-tun -streams）")
            }

            let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephSBytes)
            let sharedSecret = try key.sharedSecretFromKeyAgreement(with: peerPub)
            let sharedData = sharedSecret.withUnsafeBytes { Data($0) }
            let prk = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: sharedData), salt: psk)
            let prkData = prk.withUnsafeBytes { Data($0) }
            var fullTranscript = transcript
            fullTranscript.append(TsubasaWire.wireVersion)

            let sendKey = expandKey(prk: prkData, label: "tsubasa key c2s v0|", transcript: fullTranscript)
            let recvKey = expandKey(prk: prkData, label: "tsubasa key s2c v0|", transcript: fullTranscript)
            return TsubasaSessionKeys(
                sessionID: sid,
                caps: negotiated,
                mask: mask,
                sendKey: sendKey,
                recvKey: recvKey
            )
        }
        return nil
    }
}

// MARK: - Tsubasa 流与会话客户端

final class TsubasaStream: @unchecked Sendable {
    private static let maxReadBufferBytes = 1024 * 1024
    private static let maxPendingSegments = 256
    private static let maxPendingBytes = 512 * 1024

    let id: UInt64
    private weak var client: TsubasaClient?
    private let readableCond = NSCondition()
    private var readBuffer = Data()
    private var pendingSegments: [(offset: UInt64, data: Data)] = []
    private var pendingBytes = 0
    private var nextReadOffset: UInt64 = 0
    private var highestOffset: UInt64 = 0
    private var consumedBytes: UInt64 = 0
    private var lastCreditSent: UInt64 = 0
    private var remoteFIN = false
    private var writeClosed = false
    private var sendOffset: UInt64 = 0
    private var sendLimit: UInt64
    private var streamError: Error?
    private var datagramQueue: [Data] = []
    let isUDP: Bool

    var isAlive: Bool {
        let localAlive = readableCond.withLock {
            streamError == nil && !(remoteFIN && nextReadOffset >= highestOffset)
        }
        return localAlive && (client?.isConnected ?? false)
    }

    init(id: UInt64, client: TsubasaClient, isUDP: Bool = false, initialSendLimit: UInt64 = TsubasaClient.defaultStreamWindow) {
        self.id = id
        self.client = client
        self.isUDP = isUDP
        self.sendLimit = max(64 * 1024, initialSendLimit)
    }

    func updateSendLimit(_ newLimit: UInt64) {
        readableCond.lock()
        if newLimit > sendLimit { sendLimit = newLimit }
        readableCond.broadcast()
        readableCond.unlock()
    }

    func deliverData(offset: UInt64, data: Data, fin: Bool) {
        var overflowed = false
        readableCond.lock()
        if streamError == nil {
            let (end, endOverflow) = offset.addingReportingOverflow(UInt64(data.count))
            if !endOverflow {
                if end > highestOffset { highestOffset = end }
                if fin { remoteFIN = true }

                if end > nextReadOffset && !data.isEmpty {
                    if offset > nextReadOffset {
                        let alreadyCovered = pendingSegments.contains { seg in
                            seg.offset <= offset && seg.offset + UInt64(seg.data.count) >= end
                        }
                        if !alreadyCovered {
                            if pendingSegments.count >= Self.maxPendingSegments || pendingBytes + data.count > Self.maxPendingBytes {
                                overflowed = true
                            } else {
                                pendingSegments.append((offset, data))
                                pendingBytes += data.count
                                pendingSegments.sort { $0.offset < $1.offset }
                            }
                        }
                    } else {
                        let skip = Int(nextReadOffset - offset)
                        if skip < data.count {
                            let appendCount = data.count - skip
                            if readBuffer.count + appendCount > Self.maxReadBufferBytes {
                                overflowed = true
                            } else {
                                readBuffer.append(data[(data.startIndex + skip)...])
                                nextReadOffset = end
                            }
                        }
                        while !overflowed, let first = pendingSegments.first, first.offset <= nextReadOffset {
                            pendingSegments.removeFirst()
                            pendingBytes = max(0, pendingBytes - first.data.count)
                            let segEnd = first.offset + UInt64(first.data.count)
                            if segEnd > nextReadOffset {
                                let sSkip = Int(nextReadOffset - first.offset)
                                let segAdd = first.data.count - sSkip
                                if readBuffer.count + segAdd > Self.maxReadBufferBytes {
                                    overflowed = true
                                    break
                                }
                                readBuffer.append(first.data[(first.data.startIndex + sSkip)...])
                                nextReadOffset = segEnd
                            }
                        }
                    }
                }
                if overflowed {
                    streamError = TsubasaClientError.streamReset
                    readBuffer = Data()
                    pendingSegments.removeAll(keepingCapacity: false)
                    pendingBytes = 0
                    datagramQueue.removeAll(keepingCapacity: false)
                }
                readableCond.broadcast()
            }
        }
        readableCond.unlock()

        if overflowed {
            client?.sendStreamReset(streamID: id)
            client?.removeStream(id: id)
        }
    }

    func deliverDatagram(_ payload: Data) {
        readableCond.lock()
        if streamError == nil && datagramQueue.count < 128 {
            datagramQueue.append(payload)
        }
        readableCond.broadcast()
        readableCond.unlock()
    }

    func fail(_ error: Error) {
        readableCond.lock()
        if streamError == nil { streamError = error }
        readBuffer = Data()
        pendingSegments.removeAll(keepingCapacity: false)
        pendingBytes = 0
        datagramQueue.removeAll(keepingCapacity: false)
        readableCond.broadcast()
        readableCond.unlock()
    }

    func read(maxBytes: Int = 16384, timeout: TimeInterval = 30) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        readableCond.lock()
        defer { readableCond.unlock() }
        while true {
            if !readBuffer.isEmpty {
                let take = min(maxBytes, readBuffer.count)
                let out = Data(readBuffer.prefix(take))
                readBuffer.removeFirst(take)
                if readBuffer.isEmpty { readBuffer = Data() }
                consumedBytes += UInt64(take)
                let shouldCredit = !remoteFIN && (consumedBytes - lastCreditSent >= TsubasaClient.creditStep)
                let newCredit = consumedBytes + TsubasaClient.defaultStreamWindow
                if shouldCredit { lastCreditSent = consumedBytes }
                readableCond.unlock()
                if shouldCredit {
                    client?.sendStreamLimit(streamID: id, limit: newCredit)
                }
                client?.recordConnConsumed(UInt64(take))
                readableCond.lock()
                return out
            }
            if remoteFIN && nextReadOffset >= highestOffset {
                return Data() // EOF
            }
            if let err = streamError {
                throw err
            }
            if !readableCond.wait(until: deadline) {
                throw TsubasaClientError.timeout
            }
        }
    }

    func readDatagram(timeout: TimeInterval = 15) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        readableCond.lock()
        defer { readableCond.unlock() }
        while true {
            if !datagramQueue.isEmpty {
                return datagramQueue.removeFirst()
            }
            if let err = streamError { throw err }
            if !readableCond.wait(until: deadline) {
                throw TsubasaClientError.timeout
            }
        }
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard let client else { throw TsubasaClientError.sessionClosed }
        var remaining = data
        let chunkLimit = max(256, client.maxPayloadBudget - 64)
        while !remaining.isEmpty {
            let streamDeadline = Date().addingTimeInterval(30)
            let (offset, sendLen): (UInt64, Int) = try readableCond.withLock {
                while true {
                    if let err = streamError { throw err }
                    if writeClosed { throw TsubasaClientError.sessionClosed }
                    if sendOffset < sendLimit {
                        let avail = sendLimit - sendOffset
                        let n = Int(min(UInt64(min(chunkLimit, remaining.count)), avail))
                        let off = sendOffset
                        sendOffset += UInt64(n)
                        return (off, n)
                    }
                    if !readableCond.wait(until: streamDeadline) {
                        throw TsubasaClientError.timeout
                    }
                }
            }
            let chunk = Data(remaining.prefix(sendLen))
            try client.waitForConnSendCredit(UInt64(sendLen), timeout: 30)
            try client.sendStreamData(streamID: id, offset: offset, data: chunk, fin: false)
            remaining.removeFirst(sendLen)
        }
    }

    func sendDatagram(_ payload: Data) throws {
        guard let client else { throw TsubasaClientError.sessionClosed }
        try client.sendStreamDatagram(streamID: id, data: payload)
    }

    func closeWrite() {
        let (shouldSend, offset): (Bool, UInt64) = readableCond.withLock {
            guard !writeClosed, streamError == nil else { return (false, 0) }
            writeClosed = true
            readableCond.broadcast()
            return (true, sendOffset)
        }
        if shouldSend {
            try? client?.sendStreamData(streamID: id, offset: offset, data: Data(), fin: true)
        }
    }

    func close() {
        let (shouldSendFIN, shouldSendReset, offset): (Bool, Bool, UInt64) = readableCond.withLock {
            let hadError = (streamError != nil)
            let needReset = !remoteFIN && !hadError
            let needFIN = remoteFIN && !writeClosed && !hadError
            let off = sendOffset
            writeClosed = true
            if streamError == nil { streamError = TsubasaClientError.sessionClosed }
            readBuffer = Data()
            pendingSegments.removeAll(keepingCapacity: false)
            pendingBytes = 0
            datagramQueue.removeAll(keepingCapacity: false)
            readableCond.broadcast()
            return (needFIN, needReset, off)
        }
        if shouldSendReset {
            client?.sendStreamReset(streamID: id)
        } else if shouldSendFIN {
            try? client?.sendStreamData(streamID: id, offset: offset, data: Data(), fin: true)
        }
        client?.removeStream(id: id)
    }
}

/// 单个 Tsubasa 节点的活跃会话管理器：
/// - 维护 UDP 套接字、Wire Protocol v2 会话密钥、可靠流重传、ACK 回执与 15s 保活心跳
/// - 多条 SOCKS5 连接共享同一 Tsubasa 会话多路复用
final class TsubasaClient: @unchecked Sendable {
    static let defaultStreamWindow: UInt64 = 256 * 1024
    static let defaultConnWindow: UInt64 = 1 * 1024 * 1024
    static let creditStep: UInt64 = 128 * 1024
    private static let maxUnackedPackets = 256

    private struct SentPacket {
        var pn: UInt64
        var own: Data
        var sentAt: Date
        var retries: Int
    }

    let node: TsubasaSidecarNode
    private let logLine: @Sendable (String) -> Void
    private let lock = NSLock()
    private let fdLock = NSLock()
    private let windowCond = NSCondition()
    private var sockFD: Int32 = -1
    private var readLoopActive = false
    private var keys: TsubasaSessionKeys?
    private var token: UInt32 = UInt32.random(in: 1...UInt32.max)
    private var nextStreamID: UInt64 = 1
    private var nextPN: UInt64 = 1
    private var streams: [UInt64: TsubasaStream] = [:]
    private var unacked: [UInt64: SentPacket] = [:]
    private var closed = false

    // 发送侧流控（由对端 frameLimit(id=0) / frameWindows 推进）
    private var peerStreamWindow: UInt64 = TsubasaClient.defaultStreamWindow
    private var connSendOffset: UInt64 = 0
    private var connSendLimit: UInt64 = TsubasaClient.defaultConnWindow

    // 接收进度与 ACK
    private var recvLargest: UInt64 = 0
    private var recvSettled: UInt64 = 0
    private var recvSet: Set<UInt64> = []
    private var pendingAckCount = 0
    private var lastRecvAt = Date()
    private var lastPingAt = Date()
    private var connConsumed: UInt64 = 0
    private var connLastCredit: UInt64 = 0

    // 路径统计（用于回复服务端 0x40 报告请求）
    private var pathHighest: UInt64 = 0
    private var pathPackets: UInt64 = 0
    private var pathBytes: UInt64 = 0
    private var pathArrived = Date()

    private let ioQueue = DispatchQueue(label: "com.suanran.mengyu.tsubasa.io", qos: .userInitiated, attributes: .concurrent)

    var maxPayloadBudget: Int {
        var b = max(1200, node.mtu) - 28 - 7
        if node.obfs { b -= 17 }
        return max(512, b)
    }

    var isConnected: Bool {
        lock.withLock { !closed && sockFD >= 0 && keys != nil }
    }

    init(node: TsubasaSidecarNode, logLine: @escaping @Sendable (String) -> Void) {
        self.node = node
        self.logLine = logLine
    }

    deinit {
        close()
    }

    func connect() throws {
        guard let psk = node.pskData, psk.count == 32 else {
            throw TsubasaClientError.missingPSK
        }
        let endpoints = node.candidateEndpoints()
        guard !endpoints.isEmpty else {
            throw TsubasaClientError.noReachableEndpoint
        }
        if !node.look.isEmpty {
            logLine("[tsubasa:\(node.name)] 注意：iOS 旁路暂不发伪装 look=\(node.look) 握手，按直连 UDP 握手尝试")
        }

        let mask = TsubasaPacketMask(psk: psk, enabled: node.obfs, prefix: node.obfsPrefix)
        var lastErr: Error = TsubasaClientError.noReachableEndpoint

        for ep in endpoints {
            do {
                let (fd, sessionKeys) = try dialAndHandshake(host: ep.host, port: ep.port, psk: psk, mask: mask)
                lock.withLock {
                    self.sockFD = fd
                    self.keys = sessionKeys
                    self.closed = false
                    self.readLoopActive = true
                    self.lastRecvAt = Date()
                    self.lastPingAt = Date()
                }
                // 握手完成后立即发首个保活/探测帧，唤醒对端路径记录
                try? sendSessionFrame(Data([0x43]))
                startBackgroundLoops(fd: fd)
                logLine("[tsubasa:\(node.name)] 会话建立成功 \(ep.host):\(ep.port) sid=\(sessionKeys.sessionID) udp=\(sessionKeys.datagramsSupported)")
                return
            } catch {
                lastErr = error
                logLine("[tsubasa:\(node.name)] 端点 \(ep.host):\(ep.port) 握手失败：\(error.localizedDescription)")
            }
        }
        throw lastErr
    }

    func openTCPStream(host: String, port: UInt16) throws -> TsubasaStream {
        let target: String
        if host.contains(":") && !host.hasPrefix("[") {
            target = "[\(host)]:\(port)"
        } else {
            target = "\(host):\(port)"
        }
        return try openStream(address: target, isUDP: false)
    }

    func openUDPStream(host: String, port: UInt16) throws -> TsubasaStream {
        let target: String
        if host.contains(":") && !host.hasPrefix("[") {
            target = "udp:[\(host)]:\(port)"
        } else {
            target = "udp:\(host):\(port)"
        }
        return try openStream(address: target, isUDP: true)
    }

    private func openStream(address: String, isUDP: Bool) throws -> TsubasaStream {
        let (sid, stream): (UInt64, TsubasaStream) = try lock.withLock {
            guard !closed, keys != nil else { throw TsubasaClientError.sessionClosed }
            let id = nextStreamID
            nextStreamID += 2 // 客户端发起奇数流 ID
            let s = TsubasaStream(id: id, client: self, isUDP: isUDP, initialSendLimit: peerStreamWindow)
            streams[id] = s
            return (id, s)
        }
        do {
            try sendReliableFrames([
                TsubasaWire.StreamFrame(kind: TsubasaWire.frameOpen, id: sid, data: Data(address.utf8)),
            ])
        } catch {
            removeStream(id: sid)
            throw error
        }
        return stream
    }

    func waitForConnSendCredit(_ bytes: UInt64, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        windowCond.lock()
        defer { windowCond.unlock() }
        while true {
            let isClosed = lock.withLock { closed || keys == nil }
            if isClosed { throw TsubasaClientError.sessionClosed }
            if connSendOffset + bytes <= connSendLimit || connSendOffset < connSendLimit {
                connSendOffset += bytes
                return
            }
            if !windowCond.wait(until: deadline) {
                throw TsubasaClientError.timeout
            }
        }
    }

    private func updateConnSendLimit(_ newLimit: UInt64) {
        windowCond.lock()
        if newLimit > connSendLimit { connSendLimit = newLimit }
        windowCond.broadcast()
        windowCond.unlock()
    }

    private func updateInitialWindows(streamWindow: UInt64, connWindow: UInt64) {
        let allStreams: [TsubasaStream] = lock.withLock {
            if streamWindow > peerStreamWindow { peerStreamWindow = streamWindow }
            return Array(streams.values)
        }
        if streamWindow > 0 {
            for s in allStreams { s.updateSendLimit(streamWindow) }
        }
        if connWindow > 0 {
            updateConnSendLimit(connWindow)
        }
    }

    func sendStreamData(streamID: UInt64, offset: UInt64, data: Data, fin: Bool) throws {
        try sendReliableFrames([
            TsubasaWire.StreamFrame(
                kind: TsubasaWire.frameData,
                id: streamID,
                offset: offset,
                data: data,
                fin: fin
            ),
        ])
    }

    func sendStreamDatagram(streamID: UInt64, data: Data) throws {
        guard data.count <= max(256, maxPayloadBudget - 24) else {
            throw TsubasaClientError.socketError("UDP 数据报超过 MTU 负载上限 (\(data.count)B)")
        }
        try sendUnreliableFrames([
            TsubasaWire.StreamFrame(kind: TsubasaWire.frameDatagram, id: streamID, data: data),
        ])
    }

    func sendStreamLimit(streamID: UInt64, limit: UInt64) {
        try? sendReliableFrames([
            TsubasaWire.StreamFrame(kind: TsubasaWire.frameLimit, id: streamID, value: limit),
        ])
    }

    func sendStreamReset(streamID: UInt64) {
        try? sendReliableFrames([
            TsubasaWire.StreamFrame(kind: TsubasaWire.frameReset, id: streamID, value: 0),
        ])
    }

    func recordConnConsumed(_ n: UInt64) {
        let creditToSend: UInt64? = lock.withLock {
            connConsumed += n
            if connConsumed - connLastCredit >= Self.creditStep {
                connLastCredit = connConsumed
                return connConsumed + Self.defaultConnWindow
            }
            return nil
        }
        if let creditToSend {
            try? sendReliableFrames([
                TsubasaWire.StreamFrame(kind: TsubasaWire.frameLimit, id: 0, value: creditToSend),
            ])
        }
    }

    func removeStream(id: UInt64) {
        lock.withLock {
            _ = streams.removeValue(forKey: id)
        }
    }

    func close() {
        let (fd, ownsClose, activeStreams): (Int32, Bool, [TsubasaStream]) = lock.withLock {
            if closed { return (-1, false, []) }
            closed = true
            let f = sockFD
            sockFD = -1
            keys = nil
            let all = Array(streams.values)
            streams.removeAll()
            unacked.removeAll()
            // readLoop 运行期间由 readLoop defer 负责关闭 fd，避免并发 close/FD 复用竞争
            let directClose = !readLoopActive && f >= 0
            return (f, directClose, all)
        }
        windowCond.lock()
        windowCond.broadcast()
        windowCond.unlock()
        if fd >= 0 {
            if ownsClose {
                fdLock.withLock {
                    _ = shutdown(fd, SHUT_RDWR)
                    Darwin.close(fd)
                }
            } else {
                _ = shutdown(fd, SHUT_RDWR)
            }
        }
        for s in activeStreams {
            s.fail(TsubasaClientError.sessionClosed)
        }
    }

    // MARK: - UDP 拨号与握手

    private func dialAndHandshake(
        host: String,
        port: UInt16,
        psk: Data,
        mask: TsubasaPacketMask
    ) throws -> (Int32, TsubasaSessionKeys) {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let first = res else {
            throw TsubasaClientError.socketError("DNS 解析失败 \(host)")
        }
        defer { freeaddrinfo(res) }

        var candidates: [UnsafeMutablePointer<addrinfo>] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor, candidates.count < 4 {
            candidates.append(info)
            cursor = info.pointee.ai_next
        }

        let waitsMs: [Int32] = candidates.count > 1 ? [250, 500, 1000] : [250, 500, 1000, 2000]
        var lastError: Error = TsubasaClientError.socketError("UDP 连接失败 \(host):\(port)")

        for info in candidates {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            guard Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else {
                Darwin.close(fd)
                continue
            }

            var rcvBuf: Int32 = 524_288
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

            var handshaked = false
            defer {
                if !handshaked {
                    Darwin.close(fd)
                }
            }

            var attempts: [Curve25519.KeyAgreement.PrivateKey] = []
            var recvBuf = [UInt8](repeating: 0, count: 4096)

            for waitMs in waitsMs {
                let eph = Curve25519.KeyAgreement.PrivateKey()
                attempts.append(eph)
                let initRaw = try TsubasaSessionKeys.makeInitPacket(psk: psk, ephemeralKey: eph)
                let wire = mask.wrap(initRaw)
                let sent = wire.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return Darwin.send(fd, base, wire.count, 0)
                }
                if sent < 0 {
                    lastError = TsubasaClientError.socketError("发送握手包失败 (errno=\(errno))")
                    break
                }

                let deadline = Date().addingTimeInterval(Double(waitMs) / 1000.0)
                while true {
                    let remainMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
                    if remainMs <= 0 { break }
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let rc = poll(&pfd, 1, remainMs)
                    if rc <= 0 { break }
                    let n = recv(fd, &recvBuf, recvBuf.count, 0)
                    if n <= 0 { continue }
                    let incoming = Data(recvBuf[0..<n])
                    guard let unwrapped = mask.unwrap(incoming) else { continue }
                    do {
                        if let sessionKeys = try TsubasaSessionKeys.acceptResponsePacket(
                            psk: psk,
                            attempts: attempts,
                            packet: unwrapped,
                            mask: mask
                        ) {
                            handshaked = true
                            return (fd, sessionKeys)
                        }
                    } catch {
                        lastError = error
                    }
                }
            }
            if case TsubasaClientError.socketError = lastError {
                // 继续尝试下一个地址族（如 IPv6 不可达时回退 IPv4）
            } else {
                lastError = TsubasaClientError.timeout
            }
        }

        throw lastError
    }

    // MARK: - 帧发送、可靠重传与后台收包循环

    private func sendReliableFrames(_ frames: [TsubasaWire.StreamFrame]) throws {
        let deadline = Date().addingTimeInterval(10)
        windowCond.lock()
        while true {
            let (isClosed, count) = lock.withLock { (closed || keys == nil, unacked.count) }
            if isClosed {
                windowCond.unlock()
                throw TsubasaClientError.sessionClosed
            }
            if count < Self.maxUnackedPackets {
                break
            }
            if !windowCond.wait(until: deadline) {
                windowCond.unlock()
                throw TsubasaClientError.timeout
            }
        }
        windowCond.unlock()

        let own: Data = try lock.withLock {
            guard !closed, keys != nil else { throw TsubasaClientError.sessionClosed }
            let packetNum = nextPN
            nextPN += 1
            let oldest = unacked.keys.min() ?? packetNum
            let back = packetNum >= oldest ? (packetNum - oldest) : 0
            let encoded = TsubasaWire.encodeDataPacket(pn: packetNum, back: back, frames: frames)
            unacked[packetNum] = SentPacket(pn: packetNum, own: encoded, sentAt: Date(), retries: 0)
            return encoded
        }
        try sendStreamPayload(own)
    }

    /// 不可靠发送（专用于 UDP Datagram，避免丢包触发可靠重传风暴）
    private func sendUnreliableFrames(_ frames: [TsubasaWire.StreamFrame]) throws {
        let own: Data = try lock.withLock {
            guard !closed, keys != nil else { throw TsubasaClientError.sessionClosed }
            let packetNum = nextPN
            nextPN += 1
            let oldest = unacked.keys.min() ?? packetNum
            let back = packetNum >= oldest ? (packetNum - oldest) : 0
            return TsubasaWire.encodeDataPacket(pn: packetNum, back: back, frames: frames)
        }
        try sendStreamPayload(own)
    }

    private func sendStreamPayload(_ own: Data) throws {
        var frame = Data(capacity: 7 + own.count)
        frame.append(0x0F)
        var lenBE = UInt16(truncatingIfNeeded: own.count).bigEndian
        var tokBE = token.bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &tokBE) { frame.append(contentsOf: $0) }
        frame.append(own)
        try sendSessionFrame(frame)
    }

    private func sendSessionFrame(_ frame: Data) throws {
        let sessionKeys: TsubasaSessionKeys = try lock.withLock {
            guard !closed, sockFD >= 0, let k = keys else {
                throw TsubasaClientError.sessionClosed
            }
            return k
        }
        let sealed = try sessionKeys.seal(path: 0, frame: frame)
        let sendResult: (Int, Int32) = fdLock.withLock {
            let fd = lock.withLock { closed ? -1 : sockFD }
            guard fd >= 0 else { return (-2, EBADF) }
            let n = sealed.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.send(fd, base, sealed.count, 0)
            }
            return (n, errno)
        }
        if sendResult.0 == -2 {
            throw TsubasaClientError.sessionClosed
        }
        if sendResult.0 < 0 {
            throw TsubasaClientError.socketError("UDP send 失败 (errno=\(sendResult.1))")
        }
    }

    private func startBackgroundLoops(fd: Int32) {
        ioQueue.async { [weak self] in
            guard let self else {
                Darwin.close(fd)
                return
            }
            self.readLoop(fd: fd)
        }
        ioQueue.async { [weak self] in
            self?.maintenanceLoop()
        }
    }

    private func readLoop(fd: Int32) {
        defer {
            close()
            fdLock.withLock {
                Darwin.close(fd)
            }
            lock.withLock {
                readLoopActive = false
            }
        }
        var buf = [UInt8](repeating: 0, count: 65535)
        while isConnected {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, 500)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { break }
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { continue }
            let raw = Data(buf[0..<n])
            guard let sessionKeys = lock.withLock({ self.keys }),
                  let opened = sessionKeys.open(raw) else {
                continue
            }
            handleSessionFrame(path: opened.path, counter: opened.counter, frame: opened.frame)
        }
    }

    private func maintenanceLoop() {
        while isConnected {
            usleep(20_000) // 20ms tick
            let now = Date()
            var toResend: [Data] = []
            var shouldAck = false
            var shouldPing = false
            var timedOut = false
            var retransmitExceededPN: UInt64?

            lock.withLock {
                guard !closed else { return }
                if now.timeIntervalSince(lastRecvAt) > 55 {
                    timedOut = true
                    return
                }
                if pendingAckCount > 0 {
                    shouldAck = true
                }
                var expired: [SentPacket] = []
                for item in unacked.values {
                    let rto = min(2.0, 0.25 * pow(1.6, Double(min(item.retries, 6))))
                    if now.timeIntervalSince(item.sentAt) >= rto {
                        if item.retries >= 12 {
                            retransmitExceededPN = item.pn
                            return
                        }
                        expired.append(item)
                    }
                }
                // 按最早发送时间与包号排序，仅对实际重发的前 16 个包递增 retries 与刷新 sentAt
                if !expired.isEmpty {
                    expired.sort { a, b in
                        if a.sentAt != b.sentAt { return a.sentAt < b.sentAt }
                        return a.pn < b.pn
                    }
                    for var item in expired.prefix(16) {
                        item.retries += 1
                        item.sentAt = now
                        unacked[item.pn] = item
                        toResend.append(item.own)
                    }
                }
                if now.timeIntervalSince(lastPingAt) >= 15 {
                    lastPingAt = now
                    shouldPing = true
                }
            }

            if let failedPN = retransmitExceededPN {
                logLine("[tsubasa:\(node.name)] 可靠帧重传超限 (pn=\(failedPN))，关闭会话等待重连")
                close()
                return
            }
            if timedOut {
                logLine("[tsubasa:\(node.name)] 会话 55s 无响应，自动关闭等待按需重连")
                close()
                return
            }
            if shouldAck {
                sendAckNow()
            }
            for own in toResend {
                try? sendStreamPayload(own)
            }
            if shouldPing {
                try? sendSessionFrame(Data([0x43]))
                try? sendReliableFrames([TsubasaWire.StreamFrame(kind: TsubasaWire.framePing)])
            }
        }
    }

    private func handleSessionFrame(path: UInt8, counter: UInt64, frame rawFrame: Data) {
        let now = Date()
        let frame = Data(rawFrame)
        guard !frame.isEmpty else { return }
        let firstByte = frame[0]
        let kind = firstByte & 0x3F
        var body = frame
        var fieldsReply: Data? = nil
        let reportRequested = (firstByte & 0x40) != 0

        lock.withLock {
            lastRecvAt = now
            if pathPackets == 0 || counter > pathHighest {
                pathHighest = counter
                pathArrived = now
            }
            pathPackets += 1
            pathBytes += UInt64(frame.count + 28)
        }

        if (firstByte & 0x80) != 0, frame.count >= 3 {
            let end = frame.count - 2
            let fieldLen = Int(UInt16(frame[end]) << 8 | UInt16(frame[end + 1]))
            if fieldLen <= end - 1 {
                let start = end - fieldLen
                fieldsReply = buildFieldsAck(frame[start..<end])
                body = Data(frame[0..<start])
            }
        }
        if let fieldsReply {
            try? sendSessionFrame(fieldsReply)
        }
        if reportRequested {
            let report = buildPathReportFrame(path: path, now: now)
            try? sendSessionFrame(report)
        }

        guard kind == 0x0F, body.count >= 7 else { return }
        let pktLen = Int(UInt16(body[1]) << 8 | UInt16(body[2]))
        let pktTok = (UInt32(body[3]) << 24) | (UInt32(body[4]) << 16) | (UInt32(body[5]) << 8) | UInt32(body[6])
        guard pktTok == token, 7 + pktLen <= body.count else { return }

        let streamSlice = Data(body[7..<(7 + pktLen)])
        guard let parsed = TsubasaWire.parseStreamPacket(streamSlice) else { return }

        var isDuplicate = false
        var shouldSendImmediateAck = false
        if parsed.pn > 0 {
            lock.withLock {
                if parsed.pn <= recvSettled || recvSet.contains(parsed.pn) {
                    isDuplicate = true
                    // 收到对端重传说明上一次 ACK 可能丢失，尽快补发 ACK
                    pendingAckCount += 1
                    if pendingAckCount >= 2 {
                        shouldSendImmediateAck = true
                    }
                } else {
                    if parsed.pn > recvLargest { recvLargest = parsed.pn }
                    recvSet.insert(parsed.pn)
                    // 仅按连续序列推进 recvSettled；若对端明确推进了发送下界且集合过大则同步推进，绝不删除空洞上方的未确认 PN
                    if parsed.back <= parsed.pn {
                        let peerFloor = parsed.pn - parsed.back
                        if peerFloor > 1 && peerFloor - 1 > recvSettled && recvSet.count > 2048 {
                            recvSettled = peerFloor - 1
                            recvSet = recvSet.filter { $0 > recvSettled }
                        }
                    }
                    while recvSet.contains(recvSettled + 1) {
                        recvSettled += 1
                        recvSet.remove(recvSettled)
                    }
                    pendingAckCount += 1
                    if pendingAckCount >= 6 {
                        shouldSendImmediateAck = true
                    }
                }
            }
        }

        var ackedAny = false
        for f in parsed.frames {
            switch f.kind {
            case TsubasaWire.frameGone:
                close()
                return
            case TsubasaWire.frameTally:
                if let tally = f.tally {
                    lock.withLock {
                        for pn in unacked.keys where pn <= tally.settled {
                            unacked.removeValue(forKey: pn)
                            ackedAny = true
                        }
                    }
                }
            default:
                if !isDuplicate {
                    dispatchStreamFrame(f)
                }
            }
        }
        if ackedAny {
            windowCond.lock()
            windowCond.broadcast()
            windowCond.unlock()
        }

        if shouldSendImmediateAck {
            sendAckNow()
        }
    }

    private func dispatchStreamFrame(_ f: TsubasaWire.StreamFrame) {
        switch f.kind {
        case TsubasaWire.frameData:
            let stream = lock.withLock { streams[f.id] }
            stream?.deliverData(offset: f.offset, data: f.data, fin: f.fin)

        case TsubasaWire.frameDatagram:
            let stream = lock.withLock { streams[f.id] }
            stream?.deliverDatagram(f.data)

        case TsubasaWire.frameReset:
            let stream = lock.withLock { streams.removeValue(forKey: f.id) }
            stream?.fail(TsubasaClientError.streamReset)

        case TsubasaWire.frameLimit:
            if f.id > 0 {
                let stream = lock.withLock { streams[f.id] }
                stream?.updateSendLimit(f.value)
            } else {
                updateConnSendLimit(f.value)
            }

        case TsubasaWire.frameWindows:
            updateInitialWindows(streamWindow: f.id, connWindow: f.value)

        default:
            break
        }
    }

    private func sendAckNow() {
        let report: TsubasaWire.AckReport? = lock.withLock {
            guard recvLargest > 0 else { return nil }
            pendingAckCount = 0
            return TsubasaWire.AckReport(
                largest: recvLargest,
                settled: recvSettled,
                next: recvSettled + 1,
                more: false
            )
        }
        guard let report else { return }
        let ackOwn = TsubasaWire.encodePureAckPacket(report)
        try? sendStreamPayload(ackOwn)
    }

    private func buildFieldsAck(_ slice: Data) -> Data? {
        var pos = slice.startIndex
        var seen = Data()
        while pos + 2 <= slice.endIndex {
            let tag = slice[pos]
            let len = Int(slice[pos + 1])
            pos += 2
            guard pos + len <= slice.endIndex else { break }
            if tag >= 0x10 && tag <= 0x17 && len >= 2 && seen.count + 3 <= 255 {
                seen.append(tag)
                seen.append(slice[pos])
                seen.append(slice[pos + 1])
            }
            pos += len
        }
        guard !seen.isEmpty else { return nil }
        var out = Data([0x80, 2, UInt8(seen.count)])
        out.append(seen)
        var totalBE = UInt16(seen.count + 2).bigEndian
        withUnsafeBytes(of: &totalBE) { out.append(contentsOf: $0) }
        return out
    }

    private func buildPathReportFrame(path: UInt8, now: Date) -> Data {
        let (highest, packets, bytes, arrived) = lock.withLock {
            (pathHighest, pathPackets, pathBytes, pathArrived)
        }
        var out = Data([0x80, 1, 37, path])
        let arrivedUs = UInt64(max(0, Int64(arrived.timeIntervalSince1970 * 1_000_000)))
        for v in [highest, packets, bytes, arrivedUs] {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        let heldUs = UInt32(max(0, min(Int64(UInt32.max), Int64(now.timeIntervalSince(arrived) * 1_000_000))))
        var heldBE = heldUs.bigEndian
        withUnsafeBytes(of: &heldBE) { out.append(contentsOf: $0) }
        var lenBE = UInt16(39).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        return out
    }
}
