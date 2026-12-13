import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation(.public)
    private static func stagePeerIntent(
        _ database: any Database,
        node nodeID: UUID,
        host hostNodeID: UUID,
        in contextID: UUID
    ) async throws {
        try await KeepTalkingNode.findOrCreate(nodeID, on: database)
        _ = try await KeepTalkingNodeRelation.firstOrCreate(
            from: hostNodeID,
            to: nodeID,
            initial: .pending,
            on: database
        )
        _ = try await KeepTalkingPeerIntent.firstOrCreate(
            on: database,
            matching: { $0.filter(\.$context.$id == contextID).filter(\.$nodeID == nodeID) },
            create: { KeepTalkingPeerIntent(contextID: contextID, nodeID: nodeID) }
        )
    }

    @KeepTalkingOperation(.public)
    private static func peerIntents(
        _ database: any Database,
        in contextID: UUID? = nil
    ) async throws -> [KeepTalkingPeerIntent] {
        var query = KeepTalkingPeerIntent.query(on: database)
        if let contextID {
            query = query.filter(\.$context.$id == contextID)
        }
        return try await query.all()
    }

    @KeepTalkingOperation(.public)
    private static func removePeerIntents(
        _ database: any Database,
        node nodeID: UUID,
        in contextID: UUID? = nil
    ) async throws {
        var query = KeepTalkingPeerIntent.query(on: database).filter(\.$nodeID == nodeID)
        if let contextID {
            query = query.filter(\.$context.$id == contextID)
        }
        try await query.delete()
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func reconcilePeerIntents(
        _ database: any Database,
        from hostNodeID: UUID,
        to nodeID: UUID,
        in context: KeepTalkingContext?
    ) async throws -> Int {
        guard hostNodeID != nodeID else { return 0 }
        var query = KeepTalkingPeerIntent.query(on: database).filter(\.$nodeID == nodeID)
        if let contextID = context?.id {
            query = query.filter(\.$context.$id == contextID)
        }
        var removed = 0
        for intent in try await query.all() {
            if try await KeepTalkingActionsActuator.holdsAnyGrant(
                from: hostNodeID,
                to: nodeID,
                in: KeepTalkingContext(id: intent.$context.id)
            )(database) {
                continue
            }
            try await intent.delete(on: database)
            removed += 1
        }
        return removed
    }

    @KeepTalkingOperation(.public)
    private static func trustCovers(
        _ database: any Database,
        from fromNodeID: UUID,
        to toNodeID: UUID,
        contextID: UUID
    ) async throws -> Bool {
        let context = try await KeepTalkingContextActuator.requireContext(contextID)(database)
        return try await KeepTalkingActionsActuator.preferredTrustedRelation(
            from: fromNodeID,
            to: toNodeID,
            allowing: context
        )(database) != nil
    }
}
