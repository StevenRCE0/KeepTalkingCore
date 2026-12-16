import Foundation

/// Announces that `from` has joined voice in `contextID`. Broadcast —
/// peers use it to populate their own participant set without polling.
public struct KeepTalkingVoiceCallStartedPayload: Codable, Sendable {
    public let from: UUID
    public let contextID: UUID
    public let sessionID: UUID?

    public init(from: UUID, contextID: UUID, sessionID: UUID? = nil) {
        self.from = from
        self.contextID = contextID
        self.sessionID = sessionID
    }
}

extension KeepTalkingVoiceCallStartedPayload: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .voiceCallStarted }
    public var transportContextID: UUID? { contextID }
}

/// Announces that `from` has hung up. Broadcast — receivers remove them
/// from the participant set.
public struct KeepTalkingVoiceCallEndedPayload: Codable, Sendable {
    public let from: UUID
    public let contextID: UUID
    public let sessionID: UUID?

    public init(from: UUID, contextID: UUID, sessionID: UUID? = nil) {
        self.from = from
        self.contextID = contextID
        self.sessionID = sessionID
    }
}

extension KeepTalkingVoiceCallEndedPayload: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .voiceCallEnded }
    public var transportContextID: UUID? { contextID }
}

/// Broadcast: one line of a call's federated transcript, authored by the
/// speaking node (`from` is always the speaker — a node only ever publishes its
/// own mic). Rides the reliable context transport, NOT the lossy datagrams;
/// reconciled/backfilled as a tuned resource on `ContextSyncController`.
/// Receivers persist it into the flat `kt_voice_transcript_lines` table keyed by
/// `sessionID`; the call itself is in-memory only.
public struct KeepTalkingVoiceCallTranscriptLinePayload: Codable, Sendable {
    public let from: UUID
    public let contextID: UUID
    public let sessionID: UUID
    public let lineID: UUID
    public let sequence: Int
    public let text: String
    public let sender: KeepTalkingContextMessage.Sender
    public let timestampMs: UInt64

    public init(
        from: UUID,
        contextID: UUID,
        sessionID: UUID,
        lineID: UUID,
        sequence: Int,
        text: String,
        sender: KeepTalkingContextMessage.Sender,
        timestampMs: UInt64
    ) {
        self.from = from
        self.contextID = contextID
        self.sessionID = sessionID
        self.lineID = lineID
        self.sequence = sequence
        self.text = text
        self.sender = sender
        self.timestampMs = timestampMs
    }
}

extension KeepTalkingVoiceCallTranscriptLinePayload: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .voiceCallTranscriptLine }
    public var transportContextID: UUID? { contextID }
}
