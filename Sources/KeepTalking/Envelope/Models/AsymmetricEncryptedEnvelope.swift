import Foundation

/// Shared conformance for envelopes carrying a single
/// `KeepTalkingAsymmetricCipherEnvelope` payload.
public protocol KeepTalkingAsymmetricEncryptedEnvelope: KeepTalkingEnvelope {
    var payload: KeepTalkingAsymmetricCipherEnvelope { get }
    init(_ payload: KeepTalkingAsymmetricCipherEnvelope)
}

extension KeepTalkingAsymmetricEncryptedEnvelope {
    public var targetPeerNodeID: UUID? {
        payload.recipientNodeID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try container.decode(KeepTalkingAsymmetricCipherEnvelope.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(payload)
    }
}
