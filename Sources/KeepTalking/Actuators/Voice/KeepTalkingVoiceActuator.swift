import Foundation
import NIOConcurrencyHelpers

/// Live voice session and active-call presence detection.
public enum KeepTalkingVoiceActuator {
    /// Builds a `KeepTalkingVoiceSession` bound to `client`'s context.
    @KeepTalkingOperation(.public)
    private static func makeVoiceSession(_ kt: KeepTalkingClient) async throws -> KeepTalkingVoiceSession {
        let contextSecret = try await KeepTalkingNodesActuator.ensureGroupChatSecret(
            for: kt.config.contextID
        )(kt)
        let session = KeepTalkingVoiceSession(
            config: kt.config,
            sendEnvelope: { [weak client = kt] envelope in
                guard let client else { throw KeepTalkingClientError.clientDisconnected }

                try client.connection.send(envelope)
            },
            sendDatagram: { [weak client = kt] datagram in
                guard let client else { throw KeepTalkingClientError.clientDisconnected }

                try client.connection.sendDatagram(datagram)
            },
            frameSecret: contextSecret
        )
        let sawRunning = NIOLockedValueBox(false)
        let subscription = session.state.observe { [weak client = kt, weak session] snapshot in
            if snapshot.isRunning {
                let started = sawRunning.withLockedValue { sawRunning in
                    defer { sawRunning = true }
                    return !sawRunning
                }
                if started { client?.connection.setListening(true) }

                return
            }
            let transitionedToStopped = sawRunning.withLockedValue { $0 }
            guard transitionedToStopped, let client, let session else { return }

            clearVoiceSession(session)(client)
        }
        let previousSubscription = kt.voiceSessionSlot.withLockedValue {
            slot -> KeepTalkingSignalSubscription? in
            let previous = slot.subscription
            slot.session = session
            slot.subscription = subscription

            return previous
        }
        previousSubscription?.cancel()

        return session
    }

    @KeepTalkingOperation
    private static func clearVoiceSession(
        _ kt: KeepTalkingClient,
        _ session: KeepTalkingVoiceSession
    ) {
        let result = kt.voiceSessionSlot.withLockedValue {
            slot -> (cleared: Bool, subscription: KeepTalkingSignalSubscription?) in
            guard slot.session === session else { return (false, nil) }
            let sub = slot.subscription
            slot.session = nil
            slot.subscription = nil

            return (true, sub)
        }
        result.subscription?.cancel()
        if result.cleared {
            kt.connection.setListening(false)
            kt.onLog?("[voice] cleared active session reference")
        }
    }

    /// True if a voice call is ongoing in `contextID`.
    @KeepTalkingOperation(.public)
    private static func hasOngoingVoiceCall(
        _ kt: KeepTalkingClient,
        in contextID: UUID
    ) -> Bool {
        if kt.voiceCallPresence.hasJoinableCall(in: contextID, excluding: kt.config.node) {
            return true
        }
        if !ongoingVoiceSessionIDs(in: contextID)(kt).isEmpty {
            return true
        }
        if kt.activeVoiceSession != nil, contextID == kt.config.contextID {
            return true
        }

        return false
    }

    /// Session ids of in-memory active calls scoped to `contextID`.
    @KeepTalkingOperation(.public)
    private static func ongoingVoiceSessionIDs(
        _ kt: KeepTalkingClient,
        in contextID: UUID
    ) -> [UUID] {

        return kt.voiceCalls.activeCalls()
            .filter { $0.contextID == contextID }
            .map(\.id)
    }
}
