import Foundation

public enum KeepTalkingPushWakePurpose: String, Codable, Sendable, Hashable {
    case contextMessage = "context_message"
    case actionAuthorisation = "action_authorisation"
}

/// A handle the SFU minted for this device. `opaqueValue` is what peers send
/// wakes through: `<provider>:<base64 sealed handle>`, e.g. `apns:…`, so the
/// handle says which push service reaches the device. The scope fields are
/// this device's own bookkeeping, published so peers pick the right handle,
/// and never shown to the SFU. Every push names `id` as `kt_wake_handle`.
public struct KeepTalkingPushWakeHandle: Codable, Sendable, Hashable {
    public static let idUserInfoKey = "kt_wake_handle"

    public var id: UUID
    public var purpose: KeepTalkingPushWakePurpose
    public var contextID: UUID?
    public var relationID: UUID?
    public var actionID: UUID?
    public var opaqueValue: String

    public init(
        id: UUID,
        purpose: KeepTalkingPushWakePurpose,
        contextID: UUID? = nil,
        relationID: UUID? = nil,
        actionID: UUID? = nil,
        opaqueValue: String
    ) {
        self.id = id
        self.purpose = purpose
        self.contextID = contextID
        self.relationID = relationID
        self.actionID = actionID
        self.opaqueValue = opaqueValue
    }

    init(id: UUID, scope: KeepTalkingPushWakeMintScope, provider: KeepTalkingPushProvider, sealed: Data) {
        self.init(
            id: id,
            purpose: scope.purpose,
            contextID: scope.contextID,
            relationID: scope.relationID,
            actionID: scope.actionID,
            opaqueValue: "\(provider.rawValue):\(sealed.base64EncodedString())"
        )
    }

    public var provider: KeepTalkingPushProvider? {
        opaqueValue.split(separator: ":", maxSplits: 1).first.flatMap { KeepTalkingPushProvider(rawValue: String($0)) }
    }

    var sealedHandle: Data? {
        let parts = opaqueValue.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, provider != nil else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    public static func id(from userInfo: [AnyHashable: Any]) -> UUID? {
        (userInfo[idUserInfoKey] as? String).flatMap {
            UUID.init(uuidString: $0)
        }
    }
}

public struct KeepTalkingActionWakeRoute: Codable, Sendable, Hashable {
    public var actionID: UUID
    public var wakeHandles: [KeepTalkingPushWakeHandle]

    public init(actionID: UUID, wakeHandles: [KeepTalkingPushWakeHandle]) {
        self.actionID = actionID
        self.wakeHandles = wakeHandles
    }
}

public struct KeepTalkingPushWakeMessagePreview: Codable, Sendable, Hashable {
    public static let messageIDUserInfoKey = "kt_message_id"

    public var sender: KeepTalkingContextMessage.Sender
    public var content: String
    public var isTruncated: Bool
    public var messageID: UUID?

    public init(
        sender: KeepTalkingContextMessage.Sender,
        content: String,
        isTruncated: Bool,
        messageID: UUID? = nil
    ) {
        self.sender = sender
        self.content = content
        self.isTruncated = isTruncated
        self.messageID = messageID
    }
}

/// What a context wake seals. `.message` is the row exactly as the transport
/// carries it, sent only when it fits whole: receivers skip ids they hold, so
/// a trimmed row would never heal.
public struct KeepTalkingPushWakeContextPayload: Codable, Sendable {
    public enum Track: Codable, Sendable {
        case message(KeepTalkingContextMessage)
        case preview(KeepTalkingPushWakeMessagePreview)
    }

    public var track: Track
    public var imagePreviews: [KeepTalkingPushWakeImagePreview]?
}

public struct KeepTalkingPushWakeImagePreview: Codable, Sendable, Hashable {
    public var attachmentID: UUID
    public var mimeType: String
    public var data: Data
}

/// Takes back the notifications a context wake raised for deleted messages.
/// Sealed with the group secret, like a preview, so the relay never sees
/// which messages went.
public struct KeepTalkingPushWakeRevocation: Codable, Sendable, Hashable {
    public var messageIDs: [UUID]

    public init(messageIDs: [UUID]) {
        self.messageIDs = messageIDs
    }
}

/// What a context wake carries, sealed with the context's group secret. It
/// doesn't name the context: the device finds it from the handle the push
/// came through (see ``KeepTalkingPushWakePreviewResolver/contextID(forWakeHandle:localNodeID:on:)``).
public struct KeepTalkingPushWakeContextEnvelope: Codable, Sendable, Hashable {
    public var ciphertext: String

    public static func decode(
        from userInfo: [AnyHashable: Any]
    ) -> KeepTalkingPushWakeContextEnvelope? {
        decode(userInfo["kt_context_wake"])
    }

    /// The envelope of a silent revocation push, whose ciphertext seals a
    /// ``KeepTalkingPushWakeRevocation`` rather than a preview.
    public static func decodeRevocation(
        from userInfo: [AnyHashable: Any]
    ) -> KeepTalkingPushWakeContextEnvelope? {
        decode(userInfo["kt_context_revoke"])
    }

    private static func decode(_ value: Any?) -> KeepTalkingPushWakeContextEnvelope? {
        if let json = value as? String,
            let data = json.data(using: .utf8)
        {
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        if let object = value,
            JSONSerialization.isValidJSONObject(object),
            let data = try? JSONSerialization.data(withJSONObject: object)
        {
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        return nil
    }
}

public struct KeepTalkingPushWakeActionPayload: Codable, Sendable {
    public var contextID: UUID
    public var senderNodeID: UUID
    public var actionID: UUID
    public var cardID: UUID
    public var card: KeepTalkingContextMessage?
}

extension KeepTalkingAsymmetricCipherEnvelope {
    public static func decodePushWakeActionEnvelope(
        from userInfo: [AnyHashable: Any]
    ) -> KeepTalkingAsymmetricCipherEnvelope? {
        decode(userInfo["kt_action_wake"])
    }

    public static func decodePushWakeRevocationEnvelope(
        from userInfo: [AnyHashable: Any]
    ) -> KeepTalkingAsymmetricCipherEnvelope? {
        decode(userInfo["kt_context_revoke"])
    }

    private static func decode(_ value: Any?) -> KeepTalkingAsymmetricCipherEnvelope? {
        if let json = value as? String, let data = json.data(using: .utf8) {
            return try? JSONDecoder().decode(Self.self, from: data)
        }
        if let object = value,
            JSONSerialization.isValidJSONObject(object),
            let data = try? JSONSerialization.data(withJSONObject: object)
        {
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        return nil
    }
}

public struct KeepTalkingPushWakeMintScope: Codable, Sendable, Hashable {
    public var purpose: KeepTalkingPushWakePurpose
    public var contextID: UUID?
    public var relationID: UUID?
    public var actionID: UUID?

    public init(
        purpose: KeepTalkingPushWakePurpose,
        contextID: UUID? = nil,
        relationID: UUID? = nil,
        actionID: UUID? = nil
    ) {
        self.purpose = purpose
        self.contextID = contextID
        self.relationID = relationID
        self.actionID = actionID
    }
}

/// Where a push reaches a device: the provider, and the device's address
/// there. The wake service seals it into a handle and never shows it to
/// peers.
public enum KeepTalkingPushAddress: Sendable, Hashable {
    case apns(environment: KeepTalkingAPNsEnvironment, bundleID: String, token: Data)

    public var provider: KeepTalkingPushProvider {
        switch self {
            case .apns: .apns
        }
    }
}

/// A push service a wake service may offer. Each is optional on the
/// service's side.
public enum KeepTalkingPushProvider: String, Sendable, Hashable {
    case apns
}

public enum KeepTalkingAPNsEnvironment: UInt8, Sendable, Hashable {
    case development = 0
    case production = 1
}

enum KeepTalkingPushWakeKind: UInt8, Sendable {
    case context = 1
    case action = 2
    case revocation = 3
}

/// The wake service's answer to a send: 200 when the provider accepted the
/// push, its own status otherwise (410: the device is gone).
struct KeepTalkingPushWakeOutcome: Sendable, Hashable {
    var status: UInt16
    var reason: String

    var isAccepted: Bool { status == 200 }
}

public enum KeepTalkingPushWakeError: LocalizedError, Equatable {
    /// The wake service offers no such provider: none configured at all, or
    /// not this one. `nil` when it didn't say which.
    case providerNotConfigured(KeepTalkingPushProvider?)
    case badHandle
    case refused(status: UInt16, reason: String)

    public var errorDescription: String? {
        switch self {
            case .providerNotConfigured(let provider?):
                "The wake service has no \(provider.rawValue) provider configured."
            case .providerNotConfigured(nil): "The wake service has no provider configured for this handle."
            case .badHandle: "The wake handle isn't one this service minted."
            case .refused(let status, let reason): "The wake service refused: \(status) \(reason)"
        }
    }
}

public struct KeepTalkingApprovalTarget: Sendable, Hashable {
    static let cardKey = "kt_approval_card"
    static let contextKey = "kt_approval_context"
    static let hostKey = "kt_approval_host"

    public let card: UUID
    public let contextID: UUID
    public let hostNodeID: UUID

    public init(card: UUID, contextID: UUID, hostNodeID: UUID) {
        self.card = card
        self.contextID = contextID
        self.hostNodeID = hostNodeID
    }

    public init?(card message: KeepTalkingContextMessage) {
        guard let card = message.id, case .agentTurnContinuation(_, _, let hostNodeID, _, _, _) = message.type
        else { return nil }
        self.init(card: card, contextID: message.$context.id, hostNodeID: hostNodeID)
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard
            let card = (userInfo[Self.cardKey] as? String).flatMap(UUID.init(uuidString:)),
            let contextID = (userInfo[Self.contextKey] as? String).flatMap(UUID.init(uuidString:)),
            let hostNodeID = (userInfo[Self.hostKey] as? String).flatMap(UUID.init(uuidString:))
        else { return nil }
        self.init(card: card, contextID: contextID, hostNodeID: hostNodeID)
    }

    public var userInfo: [String: String] {
        [
            Self.cardKey: card.uuidString,
            Self.contextKey: contextID.uuidString,
            Self.hostKey: hostNodeID.uuidString,
        ]
    }
}
