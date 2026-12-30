import Foundation

/// Tracks **which contexts have a joinable voice call** and **who's in
/// each one**, fed by inbound `voiceCallStarted` / `voiceCallEnded`
/// envelopes on the client's regular transport.
///
/// This is the bystander side of the voice presence picture: a peer who
/// has NOT started their own voice session can still observe, via this
/// registry, that there's a call in progress in a given context. The
/// chat toolbar uses it to light the Voice button.
public final class KeepTalkingVoiceCallPresenceRegistry: Sendable {
    /// One row per active call participant.
    public struct Participant: Hashable, Sendable {
        public let nodeID: UUID
        public init(nodeID: UUID) {
            self.nodeID = nodeID
        }
    }

    public let state: KeepTalkingStateSignal<[UUID: Set<Participant>]>

    public init(
        state: KeepTalkingStateSignal<[UUID: Set<Participant>]> = .init([:])
    ) {
        self.state = state
    }

    /// Current participants in `contextID`. Returns an empty set when
    /// nothing is known.
    public func participants(in contextID: UUID) -> Set<Participant> {
        state.current[contextID] ?? []
    }

    /// True if any peer (other than `localNodeID`) has announced an active
    /// call in `contextID`. Convenience for the toolbar button glow.
    public func hasJoinableCall(in contextID: UUID, excluding localNodeID: UUID) -> Bool {
        guard let entries = state.current[contextID] else { return false }
        return entries.contains { $0.nodeID != localNodeID }
    }

    /// Called by the envelope handler when a `voiceCallStarted` lands.
    /// Returns true if state actually changed.
    @discardableResult
    public func recordStarted(contextID: UUID, nodeID: UUID) -> Bool {
        let participant = Participant(nodeID: nodeID)
        return state.mutate { $0[contextID, default: []].insert(participant).inserted }
    }

    /// Called on `voiceCallEnded`.
    @discardableResult
    public func recordEnded(contextID: UUID, nodeID: UUID) -> Bool {
        let participant = Participant(nodeID: nodeID)
        return state.mutate { byContext in
            guard byContext[contextID]?.remove(participant) != nil else { return false }
            if byContext[contextID]?.isEmpty == true { byContext[contextID] = nil }
            return true
        }
    }

    /// Drops every participant of `contextID`'s call whose node isn't in
    /// `online`.
    ///
    /// Presence is fed solely by `voiceCallStarted`/`voiceCallEnded` envelopes, so
    /// a peer that vanished (crash, network loss, app kill) WITHOUT a clean
    /// `ended` leaves a **ghost** participant. A ghost otherwise sticks forever:
    /// it keeps a call from ever sealing (it vetoes both the active leave-probe and
    /// the passive stale sweep) and keeps the toolbar's joinable-call glow lit.
    /// Called whenever who's online changes.
    public func retainOnline(_ online: Set<UUID>, in contextID: UUID) {
        state.mutate { byContext in
            guard let live = byContext[contextID]?.filter({ online.contains($0.nodeID) }) else { return }
            byContext[contextID] = live.isEmpty ? nil : live
        }
    }
}
