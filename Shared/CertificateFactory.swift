import Foundation
import Security

// MARK: - MITM 证书工厂（EC P-256，纯 Security 框架，无第三方库）
//
// 主 App 生成 CA（私钥存 Keychain，证书导出给用户手动安装并信任）；
// 隧道扩展用 CA 私钥按域名签发叶子证书（有效期 397 天，符合 Apple TLS 上限），
// 叶子身份经钥匙串组装为 SecIdentity 供 SecureTransport 使用。
// X.509 DER 手工编码，签名走 SecKeyCreateSignature(ECDSA-SHA256)。

struct CACertificateMaterial: Sendable {
    var certificateDER: Data
    /// CA 私钥原始表示（EC 私钥 97 字节格式），只在本机进程间传递，不进日志。
    var privateKeyData: Data
}

enum CertificateFactory {
    // MARK: 密钥

    static func generateECKeyPair() -> (privateKey: SecKey, publicKey: SecKey)? {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attrs as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey) else {
            return nil
        }
        return (privateKey, publicKey)
    }

    static func privateKey(from data: Data) -> SecKey? {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        return SecKeyCreateWithData(data as CFData, attrs as CFDictionary, &error)
    }

    static func externalRepresentation(_ key: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        return SecKeyCopyExternalRepresentation(key, &error) as Data?
    }

    // MARK: CA 与叶子证书

    static func makeCA(commonName: String = "MengYu MITM CA") -> CACertificateMaterial? {
        guard let (privateKey, publicKey) = generateECKeyPair(),
              let keyData = externalRepresentation(privateKey) else { return nil }
        let tbs = tbsCertificate(
            issuerCN: commonName, subjectCN: commonName,
            publicKey: publicKey, isCA: true, dnsNames: [],
            validityDays: 3650)
        guard let der = sign(tbs: tbs, with: privateKey) else { return nil }
        return CACertificateMaterial(certificateDER: der, privateKeyData: keyData)
    }

    static func makeLeaf(
        host: String,
        ca: CACertificateMaterial,
        sharedKeyPair: (privateKey: SecKey, publicKey: SecKey)? = nil
    ) -> (certificateDER: Data, privateKey: SecKey)? {
        guard let caKey = privateKey(from: ca.privateKeyData),
              let (leafKey, leafPublic) = sharedKeyPair ?? generateECKeyPair() else { return nil }
        let tbs = tbsCertificate(
            issuerCN: "MengYu MITM CA", subjectCN: host,
            publicKey: leafPublic, isCA: false, dnsNames: [host],
            validityDays: 397)
        guard let der = sign(tbs: tbs, with: caKey) else { return nil }
        return (der, leafKey)
    }

    static func deleteIdentityItems(label: String) {
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
        ]
        SecItemDelete(certQuery as CFDictionary)
        let keyQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrLabel as String: label,
        ]
        SecItemDelete(keyQuery as CFDictionary)
    }

    /// 把叶子证书+私钥放入钥匙串并取出 SecIdentity（SecureTransport 需要）。
    static func identity(
        certificateDER: Data, privateKey: SecKey, label: String
    ) -> SecIdentity? {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData)
        else { return nil }
        // 先清同名旧证书，避免重复添加失败（共享私钥时保留 key，避免删掉其他域名的 identity 匹配）。
        let certDeleteQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
        ]
        SecItemDelete(certDeleteQuery as CFDictionary)

        let keyAttrs: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: privateKey,
            kSecAttrLabel as String: "mengyu-mitm-leaf-key",
            kSecAttrIsPermanent as String: true,
        ]
        var status = SecItemAdd(keyAttrs as CFDictionary, nil)
        if status != errSecSuccess && status != errSecDuplicateItem {
            return nil
        }
        let certAttrs: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: label,
        ]
        status = SecItemAdd(certAttrs as CFDictionary, nil)
        if status != errSecSuccess && status != errSecDuplicateItem {
            return nil
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: label,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item else { return nil }
        return (item as! SecIdentity)
    }

    // MARK: X.509 DER 编码

    private static func sign(tbs: Data, with key: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) as Data?
        else { return nil }
        var cert = Data()
        cert.append(tbs)
        cert.append(algorithmIdentifier())
        cert.append(der(tag: 0x03, content: Data([0x00]) + signature))
        return der(tag: 0x30, content: cert)
    }

    private static func tbsCertificate(
        issuerCN: String, subjectCN: String, publicKey: SecKey,
        isCA: Bool, dnsNames: [String], validityDays: Int
    ) -> Data {
        var body = Data()
        // version [0] EXPLICIT INTEGER 2 (v3)
        body.append(der(tag: 0xA0, content: derInteger(Data([2]))))
        // serial：随机 8 字节，正数
        var serial = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        serial[0] &= 0x7F
        if serial[0] == 0 { serial[0] = 1 }
        body.append(derInteger(serial))
        body.append(algorithmIdentifier())
        body.append(name(commonName: issuerCN))
        body.append(validity(days: validityDays))
        body.append(name(commonName: subjectCN))
        body.append(subjectPublicKeyInfo(publicKey))
        body.append(der(tag: 0xA3, content: extensions(
            isCA: isCA, dnsNames: dnsNames)))
        return der(tag: 0x30, content: body)
    }

    /// ecdsa-with-SHA256: 1.2.840.10045.4.3.2
    private static func algorithmIdentifier() -> Data {
        der(tag: 0x30, content: oid([1, 2, 840, 10045, 4, 3, 2]))
    }

    private static func name(commonName: String) -> Data {
        // RDNSequence: SET { SEQUENCE { OID 2.5.4.3, UTF8String } }
        let attr = der(tag: 0x30, content:
            oid([2, 5, 4, 3]) + der(tag: 0x0C, content: Data(commonName.utf8)))
        return der(tag: 0x30, content: der(tag: 0x31, content: attr))
    }

    private static func validity(days: Int) -> Data {
        let now = Date().addingTimeInterval(-3600)
        let expiry = now.addingTimeInterval(TimeInterval(days) * 86400)
        return der(tag: 0x30, content:
            generalizedTime(now) + generalizedTime(expiry))
    }

    private static func generalizedTime(_ date: Date) -> Data {
        // X.509/RFC5280: 2050 年前必须 UTCTime，之后 GeneralizedTime。
        // 严格校验器（Cronet 等）会拒 GeneralizedTime 的叶子/CA。
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let year = cal.component(.year, from: date)
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        if year < 2050 {
            fmt.dateFormat = "yyMMddHHmmss'Z'"
            return der(tag: 0x17, content: Data(fmt.string(from: date).utf8))
        }
        fmt.dateFormat = "yyyyMMddHHmmss'Z'"
        return der(tag: 0x18, content: Data(fmt.string(from: date).utf8))
    }

    private static func subjectPublicKeyInfo(_ publicKey: SecKey) -> Data {
        // id-ecPublicKey 1.2.840.10045.2.1 + prime256v1 1.2.840.10045.3.1.7
        let alg = der(tag: 0x30, content:
            oid([1, 2, 840, 10045, 2, 1]) + oid([1, 2, 840, 10045, 3, 1, 7]))
        let point = externalRepresentation(publicKey) ?? Data()
        return der(tag: 0x30, content:
            alg + der(tag: 0x03, content: Data([0x00]) + point))
    }

    private static func extensions(isCA: Bool, dnsNames: [String]) -> Data {
        var exts = Data()
        // basicConstraints 2.5.29.19 critical
        let bcValue = isCA
            ? der(tag: 0x30, content: der(tag: 0x01, content: Data([0xFF])))
            : der(tag: 0x30, content: Data())
        exts.append(extensionDER(
            oid: [2, 5, 29, 19], critical: true, value: bcValue))
        // keyUsage 2.5.29.15 critical
        // CA: keyCertSign(5)+cRLSign(6) = 0x06, unused 1 bit
        // leaf: digitalSignature(0) = 0x80, unused 7 bits
        let kuValue = isCA
            ? der(tag: 0x03, content: Data([0x01, 0x06]))
            : der(tag: 0x03, content: Data([0x07, 0x80]))
        exts.append(extensionDER(
            oid: [2, 5, 29, 15], critical: true, value: kuValue))
        if !isCA {
            // extKeyUsage 2.5.29.37: serverAuth 1.3.6.1.5.5.7.3.1
            let ekuValue = der(tag: 0x30, content: oid([1, 3, 6, 1, 5, 5, 7, 3, 1]))
            exts.append(extensionDER(
                oid: [2, 5, 29, 37], critical: false, value: ekuValue))
            // subjectAltName 2.5.29.17: dNSName IA5String [2]
            var sanBody = Data()
            for host in dnsNames {
                sanBody.append(der(tag: 0x82, content: Data(host.utf8)))
            }
            let sanValue = der(tag: 0x30, content: sanBody)
            exts.append(extensionDER(
                oid: [2, 5, 29, 17], critical: false, value: sanValue))
        }
        return der(tag: 0x30, content: exts)
    }

    private static func extensionDER(oid arcs: [Int], critical: Bool, value: Data) -> Data {
        var body = oid(arcs)
        if critical {
            body.append(der(tag: 0x01, content: Data([0xFF])))
        }
        body.append(der(tag: 0x04, content: value))
        return der(tag: 0x30, content: body)
    }

    // MARK: DER 基础件

    static func der(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    private static func derInteger(_ bytes: Data) -> Data {
        var content = bytes
        if let first = content.first, first & 0x80 != 0 {
            content = Data([0x00]) + content
        }
        return der(tag: 0x02, content: content)
    }

    private static func oid(_ arcs: [Int]) -> Data {
        guard arcs.count >= 2 else { return Data() }
        var body = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for arc in arcs.dropFirst(2) {
            var stack: [UInt8] = [UInt8(arc & 0x7F)]
            var value = arc >> 7
            while value > 0 {
                stack.insert(UInt8(value & 0x7F) | 0x80, at: 0)
                value >>= 7
            }
            body.append(contentsOf: stack)
        }
        return der(tag: 0x06, content: body)
    }

    static func pem(_ der: Data, label: String = "CERTIFICATE") -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }
}
