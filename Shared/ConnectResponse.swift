import Foundation

/// CONNECT 响应头纯解析（自测覆盖粘包剩余字节）。
enum ConnectResponse {
    /// 从原始字节解析状态码与头部之后剩余字节；头部不完整返回 nil。
    static func parse(_ data: Data) -> (status: Int, leftover: Data)? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter) else { return nil }
        let headData = data[..<range.lowerBound]
        guard let head = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1),
              let status = statusCode(headerBlock: head) else { return nil }
        return (status, Data(data[range.upperBound...]))
    }

    static func statusCode(headerBlock: String) -> Int? {
        guard let first = headerBlock.components(separatedBy: "\r\n").first,
              first.hasPrefix("HTTP/") else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count > 1 else { return nil }
        return Int(parts[1])
    }
}
