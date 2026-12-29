#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    /// Fails when the peer isn't reachable right now; resending later is the
    /// caller's to decide.
    public func sendPlanShare(_ envelope: KeepTalkingPlanShareEnvelope, to nodeID: UUID) throws {
        try send(envelope, to: nodeID)
    }
}
#endif
