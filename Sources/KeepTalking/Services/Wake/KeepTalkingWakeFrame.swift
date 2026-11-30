import Foundation

/// Frames of the SFU's push wake service (ALPN `keeptalking/wake/1`;
/// `KeepTalkingSFU` `src/wake/mod.rs` is the reference). One bidirectional
/// stream carries requests; each is answered, in order, with one response.
enum KeepTalkingWakeFrame {
    static let alpn = Data("keeptalking/wake/1".utf8)
    static let maxFrameLength = 8 * 1024

    enum Tag {
        static let mint: UInt8 = 0x51
        static let send: UInt8 = 0x52
        static let minted: UInt8 = 0x61
        static let result: UInt8 = 0x62
    }

    enum Request {
        case mint(purposes: [KeepTalkingPushWakePurpose], address: KeepTalkingPushAddress)
        case send(kind: KeepTalkingPushWakeKind, provider: KeepTalkingPushProvider, handle: Data, payload: Data)
    }

    enum Response: Equatable {
        case minted([Minted])
        case result(status: UInt16, reason: String)

        /// 501: the service has no such provider configured; the reason
        /// names it.
        static let notConfigured: UInt16 = 501

        func mintedHandles(for address: KeepTalkingPushAddress) throws -> [(id: UUID, handle: Data)] {
            switch self {
                case .minted(let minted):
                    return minted.map { ($0.id, $0.handle) }
                case .result(Self.notConfigured, _):
                    throw KeepTalkingPushWakeError.providerNotConfigured(address.provider)
                case .result(let status, let reason):
                    throw KeepTalkingPushWakeError.refused(status: status, reason: reason)
            }
        }

        func sendOutcome(for provider: KeepTalkingPushProvider) throws -> KeepTalkingPushWakeOutcome {
            switch self {
                case .result(Self.notConfigured, _):
                    throw KeepTalkingPushWakeError.providerNotConfigured(provider)
                case .result(let status, let reason):
                    return KeepTalkingPushWakeOutcome(status: status, reason: reason)
                case .minted:
                    throw CodingError.unknownTag(Tag.minted)
            }
        }
    }

    struct Minted: Equatable {
        var id: UUID
        var handle: Data
    }

    enum CodingError: Error {
        case tooLong
        case badLength(Int)
        case unknownTag(UInt8)
    }

    /// `[u32 BE len][u8 tag][body]`, as every SFU stream frames.
    static func framed(tag: UInt8, body: Data) -> Data {
        var out = Data(capacity: 5 + body.count)
        out.appendBigEndian(UInt32(1 + body.count))
        out.append(tag)
        out.append(body)
        return out
    }

    /// Validates the 4-byte length prefix and returns how many bytes follow.
    static func frameLength(fromPrefix prefix: Data) throws -> Int {
        guard prefix.count == 4 else { throw CodingError.badLength(prefix.count) }
        let length = Int(prefix.readBigEndianUInt32(at: prefix.startIndex))
        guard (1...maxFrameLength).contains(length) else { throw CodingError.badLength(length) }
        return length
    }

    static func encode(_ request: Request) throws -> Data {
        var body = Data()
        switch request {
            case .mint(let purposes, let address):
                body.append(UInt8(purposes.count))
                body.append(contentsOf: purposes.map(\.wireByte))
                switch address {
                    case .apns(let environment, let bundleID, let token):
                        let topic = Data(bundleID.utf8)
                        guard topic.count <= 255, token.count <= 255 else { throw CodingError.tooLong }
                        body.append(KeepTalkingPushProvider.apns.wireByte)
                        body.append(environment.rawValue)
                        body.append(UInt8(topic.count))
                        body.append(topic)
                        body.append(UInt8(token.count))
                        body.append(token)
                }
                return framed(tag: Tag.mint, body: body)
            case .send(let kind, let provider, let handle, let payload):
                guard handle.count <= Int(UInt16.max) else { throw CodingError.tooLong }
                body.append(kind.rawValue)
                body.append(provider.wireByte)
                body.appendBigEndian(UInt16(handle.count))
                body.append(handle)
                body.append(payload)
                return framed(tag: Tag.send, body: body)
        }
    }

    /// Decodes `[tag][body]` (the bytes after the length prefix).
    static func decodeResponse(_ frame: Data) throws -> Response {
        var reader = ByteReader(frame)
        let tag = try reader.byte()
        switch tag {
            case Tag.minted:
                let count = Int(try reader.byte())
                var minted: [Minted] = []
                for _ in 0..<count {
                    let id = UUID(rfc4122Bytes: try reader.bytes(16))
                    let length = Int(try reader.uint16())
                    minted.append(Minted(id: id, handle: try reader.bytes(length)))
                }
                return .minted(minted)
            case Tag.result:
                let status = try reader.uint16()
                return .result(status: status, reason: String(decoding: reader.rest(), as: UTF8.self))
            default:
                throw CodingError.unknownTag(tag)
        }
    }
}

extension KeepTalkingPushProvider {
    /// The SFU's byte for the provider; `rawValue` is its name.
    var wireByte: UInt8 {
        switch self {
            case .apns: 0x01
        }
    }
}

extension KeepTalkingPushWakePurpose {
    var wireByte: UInt8 {
        switch self {
            case .contextMessage: 1
            case .actionAuthorisation: 2
        }
    }
}
