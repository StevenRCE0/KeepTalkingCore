import Crypto
import Foundation
import NIOConcurrencyHelpers

/// Coordinates in-flight bidirectional trust handshakes, request deduplication,
/// timeouts, and disconnect/cancellation unwinding.
final class TrustHandshakeCoordinator: Sendable {
    struct State: Sendable {
        var pendingSessions: [UUID: KeepTalkingPendingTrustSession] = [:]
        var incomingHandler: KeepTalkingIncomingTrustHandler?
        var handledRequestSessionIDs: Set<UUID> = []
    }

    private let ttlSeconds: UInt64
    private let state = NIOLockedValueBox(State())

    init(ttlSeconds: UInt64 = 60) {
        self.ttlSeconds = ttlSeconds
    }

    func setIncomingHandler(_ handler: KeepTalkingIncomingTrustHandler?) {
        state.withLockedValue { $0.incomingHandler = handler }
    }

    func incomingHandler() -> KeepTalkingIncomingTrustHandler? {
        state.withLockedValue { $0.incomingHandler }
    }

    func claimIncomingRequest(sessionID: UUID) -> Bool {
        state.withLockedValue {
            $0.handledRequestSessionIDs.insert(sessionID).inserted
        }
    }

    func releaseIncomingRequestClaim(sessionID: UUID) {
        state.withLockedValue {
            _ = $0.handledRequestSessionIDs.remove(sessionID)
        }
    }

    func pendingSession(for sessionID: UUID) -> KeepTalkingPendingTrustSession? {
        state.withLockedValue { $0.pendingSessions[sessionID] }
    }

    func insertPendingSession(_ session: KeepTalkingPendingTrustSession) {
        state.withLockedValue { $0.pendingSessions[session.sessionID] = session }
    }

    /// Registers an initiator trust session unless the calling task was already cancelled.
    /// When `false` is returned, any supplied `timeoutTask` is cancelled and the caller
    /// must resume `continuation` with `CancellationError()`.
    func registerInitiatorSession(
        sessionID: UUID,
        peerNodeID: UUID,
        contextID: UUID,
        localEphemeralPriv: Curve25519.KeyAgreement.PrivateKey,
        localEphemeralPub: Data,
        continuation: CheckedContinuation<KeepTalkingTrustOutcome, Error>,
        timeoutTask: Task<Void, Never>
    ) -> Bool {
        let registered = state.withLockedValue { state -> Bool in
            if Task.isCancelled {
                return false
            }
            state.pendingSessions[sessionID] = KeepTalkingPendingTrustSession(
                sessionID: sessionID,
                role: .initiator,
                peerNodeID: peerNodeID,
                contextID: contextID,
                scope: nil,
                scopeWire: nil,
                localEphemeralPriv: localEphemeralPriv,
                localEphemeralPub: localEphemeralPub,
                peerEphemeralPub: nil,
                createdAt: Date(),
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            return true
        }
        if !registered {
            timeoutTask.cancel()
        }
        return registered
    }

    func updatePendingSessionScope(
        sessionID: UUID,
        scope: KeepTalkingNodeTrustScope,
        scopeWire: KeepTalkingTrustScopeWire
    ) -> Bool {
        state.withLockedValue { state in
            guard var current = state.pendingSessions[sessionID] else {
                return false
            }
            current.scope = scope
            current.scopeWire = scopeWire
            state.pendingSessions[sessionID] = current
            return true
        }
    }

    func takePendingSession(sessionID: UUID) -> KeepTalkingPendingTrustSession? {
        state.withLockedValue {
            $0.pendingSessions.removeValue(forKey: sessionID)
        }
    }

    func settleSession(sessionID: UUID, outcome: KeepTalkingTrustOutcome) {
        guard let session = takePendingSession(sessionID: sessionID) else { return }
        session.timeoutTask?.cancel()
        session.continuation?.resume(returning: outcome)
    }

    func failSession(sessionID: UUID, error: Error) {
        guard let session = takePendingSession(sessionID: sessionID) else { return }
        session.timeoutTask?.cancel()
        session.continuation?.resume(throwing: error)
    }

    func failAllPending(error: Error) {
        let sessions = state.withLockedValue { state -> [KeepTalkingPendingTrustSession] in
            let values = Array(state.pendingSessions.values)
            state.pendingSessions.removeAll()
            return values
        }
        for session in sessions {
            session.timeoutTask?.cancel()
            session.continuation?.resume(throwing: error)
        }
    }

    func makeTimeoutTask(sessionID: UUID) -> Task<Void, Never> {
        let ttl = ttlSeconds
        return Task { [weak self] in
            try? await Task.sleep(nanoseconds: ttl * 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            settleSession(sessionID: sessionID, outcome: .timedOut)
        }
    }
}
