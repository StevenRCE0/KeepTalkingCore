import Foundation

/// Transport send/dispatch entry points and incoming envelope pipeline.
public enum KeepTalkingTransferActuator {
    /// Sends to the context's room, or to `envelope.targetPeerNodeID` alone.
    @KeepTalkingOperation
    private static func sendEnvelope(
        _ kt: any KeepTalkingReceivingContext,
        _ envelope: any KeepTalkingEnvelope
    ) throws {
        try kt.send(envelope)
    }

    /// Encrypts `envelope` for its recipient, then sends it.
    @KeepTalkingOperation
    private static func sendTrustedEnvelope(
        _ kt: any KeepTalkingReceivingContext,
        _ envelope: any KeepTalkingEnvelope,
        cryptorSource: @escaping KeepTalkingTrustedEnvelopeCryptorSource
    ) async throws {
        guard let cryptor = try await cryptorSource(envelope) else {
            throw KeepTalkingTrustedEnvelopeCryptorError.missingCryptor(envelope.kind)
        }
        try sendEnvelope(try await cryptor.encrypt(envelope))(kt)
    }

    @KeepTalkingOperation
    private static func handleTransportEnvelope(
        _ kt: KeepTalkingClient,
        _ envelope: any KeepTalkingEnvelope
    ) async {
        do {
            try await handleIncomingEnvelope(envelope)(kt)
        } catch {
            kt.onLog?(
                "[client] failed handling \(envelope.kind.rawValue) envelope error=\(error.localizedDescription)"
            )
        }
    }

    @KeepTalkingOperation
    private static func handleIncomingEnvelope(
        _ kt: KeepTalkingClient,
        _ envelope: any KeepTalkingEnvelope
    ) async throws {
        let applied: Bool
        if let handled = try await clientHandlers.handle(envelope, kt) {
            applied = handled
        } else {
            applied = try await receivingHandlers.handle(envelope, kt) ?? true
        }
        if let ended = envelope as? KeepTalkingVoiceCallEndedPayload {
            KeepTalkingVoiceActuator.handleVoiceCallEndedProbe(ended)(kt)
        }
        kt.activeVoiceSession?.receiveVoiceEnvelope(envelope)
        guard applied else { return }
        kt.signals.envelopes.send(envelope)
    }
}
