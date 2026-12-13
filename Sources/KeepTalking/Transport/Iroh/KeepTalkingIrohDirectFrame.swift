import Foundation

enum KeepTalkingIrohDirectFrame {
    static let alpn = Data("keeptalking/direct/1".utf8)
    static let streamHeaderLength = 1 + 1 + 16 + KeepTalkingDirectCrypto.publicKeyLength
    static let maxFrameLength = 8 << 20
    static let maxUntrustedFrameLength = 4 * 1024
    static let batchBytes = 512 * 1024

    enum Kind: UInt8, Sendable {
        case envelope = 0x01
        case hello = 0x02
        case confirm = 0x03

        var associatedData: Data { Data([rawValue]) }
    }

    enum CloseCode: Int64, Sendable {
        case normal = 0
        case ioFailed = 1
        case staleKey = 0x10
        case versionMismatch = 0x11
        case senderMismatch = 0x12
        case notAllowed = 0x13
        case superseded = 0x14
        case handshakeTimeout = 0x15
        case protocolViolation = 0x16
    }

    static func encode(_ kind: Kind, _ body: Data) -> Data {
        var frame = Data(capacity: 5 + body.count)
        frame.appendBigEndian(UInt32(1 + body.count))
        frame.append(kind.rawValue)
        frame.append(body)

        return frame
    }

    static func peerCloseCode(_ reason: String) -> Int64? {
        let prefix = "closed by peer: "
        guard reason.hasPrefix(prefix) else { return nil }
        let detail = reason.dropFirst(prefix.count)
        if let code = Int64(detail) { return code }
        guard detail.hasSuffix(")"), let open = detail.range(of: "(code ", options: .backwards) else { return nil }

        return Int64(detail[open.upperBound..<detail.index(before: detail.endIndex)])
    }
}
