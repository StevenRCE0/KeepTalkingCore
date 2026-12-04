import Foundation

/// Transport send/dispatch entry points and incoming envelope pipeline.
public enum KeepTalkingTransferActuator {
    /// Sends to the context's room, or to `envelope.targetPeerNodeID` alone.
    @KeepTalkingOperation
    private static func sendEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: any KeepTalkingEnvelope
    ) throws {
        try kt.connection.send(envelope)
    }

    /// Encrypts `envelope` for its recipient, then sends it.
    @KeepTalkingOperation
    private static func sendTrustedEnvelope(
        _ kt: KeepTalkingClientContext,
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
        _ kt: KeepTalkingClientContext,
        _ envelope: any KeepTalkingEnvelope
    ) async {
        if envelope.kind.isTrustHandshake {
            await KeepTalkingTrustActuator.handleIncomingTrustEnvelope(envelope)(kt)

            return
        }
        do {
            try await handleIncomingEnvelope(envelope)(kt)
        } catch {
            kt.onLog?(
                "[client] failed handling \(envelope.kind.rawValue) envelope error=\(error.localizedDescription)"
            )
        }
    }

    static func buildEnvelopeHandlers(
        for client: KeepTalkingClient
    ) -> KeepTalkingEnvelopeAsyncHandlers {
        var handlers = KeepTalkingEnvelopeAsyncHandlers()
        handlers.registerMessagingHandlers(for: client)
        handlers.registerNodeHandlers(for: client)
        handlers.registerContextSyncHandlers(for: client)
        handlers.registerActionCallHandlers(for: client)
        handlers.registerActionCatalogHandlers(for: client)
        handlers.registerVoiceCallHandlers(for: client)
        handlers.registerBlobTransferHandlers(for: client)
        handlers.registerWorkspaceHandlers(for: client)

        return handlers
    }

    @KeepTalkingOperation
    private static func handleIncomingEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: any KeepTalkingEnvelope
    ) async throws {
        let applied = try await kt.envelopeHandlers.handle(envelope, kt)
        kt.activeVoiceSession?.receiveVoiceEnvelope(envelope)
        guard applied else { return }
        kt.signals.envelopes.send(envelope)
    }
}
