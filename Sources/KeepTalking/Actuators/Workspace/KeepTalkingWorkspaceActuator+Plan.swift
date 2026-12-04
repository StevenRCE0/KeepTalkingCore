import FluentKit
import Foundation

extension KeepTalkingWorkspaceActuator {
    /// Binds a ghost peer slot to a trusted node and drives plan progression.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func bindWorkspacePlanPeer(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord,
        peerID: UUID,
        toNodeID nodeID: UUID
    ) async throws -> Bool {
        guard let contextID = record.contextID else {
            throw KeepTalkingWorkspacePlanError.contextNotEstablished
        }
        guard
            try await KeepTalkingTrustActuator.trustAlreadyCovers(
                from: kt.config.node,
                to: nodeID,
                contextID: contextID
            )(kt.database)
        else {
            throw KeepTalkingWorkspacePlanError.nodeNotTrusted(nodeID)
        }

        _ = try record.recordBinding(peerID: peerID, nodeID: nodeID)
        try await record.save(on: kt.localStore.database)

        var grantError: (any Error)?
        do {
            try await applyWorkspacePlanPeerGrants(
                record,
                peerID: peerID,
                toNodeID: nodeID
            )(kt)
        } catch {
            grantError = error
        }

        if let alias = record.plan?.peers.first(where: { $0.id == peerID })?.alias {
            try? await KeepTalkingNodesActuator.setAlias(
                alias,
                for: .node(nodeID),
                scopeContextID: contextID,
                blobStore: kt.blobStore
            )(kt.database)
        }

        try await sweepWorkspacePlanFromPeerSlots(record)(kt)
        let finalized = try await finalizeWorkspacePlanRecordIfComplete(record)(kt)
        if let grantError { throw grantError }

        return finalized
    }

    @KeepTalkingOperation(.public)
    private static func applyWorkspacePlanPeerGrants(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord,
        peerID: UUID,
        toNodeID nodeID: UUID
    ) async throws {
        guard
            let contextID = record.contextID,
            let peer = record.plan?.peers.first(where: { $0.id == peerID }),
            !peer.grantedActions.isEmpty
        else { return }

        let fulfillments = record.fulfillment.actionFulfillments
        var transaction = KeepTalkingGrantTransaction()
        for slotID in peer.grantedActions {
            guard let realActionID = fulfillments[slotID] else { continue }
            transaction.grant(in: contextID, actionID: realActionID, to: nodeID)
        }
        guard !transaction.isEmpty else { return }
        try await KeepTalkingActionsActuator.grantActionPermission(
            transaction: transaction,
            lane: .plan
        )(kt)
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func fulfillWorkspacePlanSlot(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord,
        planActionID: UUID,
        withActionID actionID: UUID
    ) async throws -> Bool {
        try record.fulfill(planActionID: planActionID, withActionID: actionID)
        try await record.save(on: kt.localStore.database)

        if let contextID = record.contextID, let plan = record.plan {
            let bindings = record.fulfillment.peerBindings
            var transaction = KeepTalkingGrantTransaction()
            for peer in plan.peers where peer.grantedActions.contains(planActionID) {
                guard let nodeID = bindings[peer.id] else { continue }
                transaction.grant(in: contextID, actionID: actionID, to: nodeID)
            }
            if !transaction.isEmpty {
                try? await KeepTalkingActionsActuator.grantActionPermission(
                    transaction: transaction,
                    lane: .plan
                )(kt)
            }
        }

        return try await finalizeWorkspacePlanRecordIfComplete(record)(kt)
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func sweepWorkspacePlanFromPeerSlots(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord
    ) async throws -> Int {
        guard record.contextID != nil, let plan = record.plan else { return 0 }
        let state = record.fulfillment

        var fulfilled = 0
        for slot in plan.actions {
            guard
                state.actionFulfillments[slot.id] == nil,
                case .fromPeer(let peerID) = slot.source,
                let nodeID = state.peerBindings[peerID]
            else { continue }

            let hosted = try await KeepTalkingAction.query(on: kt.localStore.database)
                .filter(\.$node.$id == nodeID)
                .all()
            guard
                let match = hosted.first(where: {
                    $0.actionLabel.caseInsensitiveCompare(slot.name) == .orderedSame
                }),
                let matchID = match.id
            else { continue }

            try record.fulfill(planActionID: slot.id, withActionID: matchID)
            fulfilled += 1
        }

        guard fulfilled > 0 else { return 0 }
        try await record.save(on: kt.localStore.database)
        try await finalizeWorkspacePlanRecordIfComplete(record)(kt)

        return fulfilled
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func finalizeWorkspacePlanRecordIfComplete(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord
    ) async throws -> Bool {
        guard record.isComplete else { return false }
        try await record.delete(on: kt.localStore.database)

        return true
    }

    @KeepTalkingOperation(.public)
    private static func applyWorkspacePlanSideNotes(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord
    ) async throws {
        guard let contextID = record.contextID else {
            throw KeepTalkingWorkspacePlanError.contextNotEstablished
        }
        for note in record.pendingSideNotes {
            try await KeepTalkingMessagingActuator.upsertSideNote(
                key: note.key,
                value: note.value,
                in: contextID
            )(kt)
            record.recordSideNoteApplied(note.key)
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func requestWorkspacePlanPeerAction(
        _ kt: KeepTalkingClientContext,
        _ record: KeepTalkingWorkspacePlanRecord,
        planActionID: UUID,
        fromNodeID nodeID: UUID
    ) async throws -> UUID? {
        guard let contextID = record.contextID else {
            throw KeepTalkingWorkspacePlanError.contextNotEstablished
        }
        guard
            let plan = record.plan,
            let slot = plan.actions.first(where: { $0.id == planActionID })
        else {
            throw KeepTalkingWorkspacePlanError.unknownPlanAction(planActionID)
        }
        guard
            let context = try await KeepTalkingContext.find(
                contextID,
                on: kt.localStore.database
            )
        else {
            throw KeepTalkingWorkspacePlanError.contextNotConnected(contextID)
        }

        let intention = [slot.name, slot.description ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " \u{2014} ")
        let createdActionID = try await KeepTalkingOrchestrationActuator.requestActionCreation(
            onNodeID: nodeID,
            intention: intention,
            in: context
        )(kt)

        guard let createdActionID else {
            try await sweepWorkspacePlanFromPeerSlots(record)(kt)

            return record.fulfillment.actionFulfillments[planActionID]
        }
        try await fulfillWorkspacePlanSlot(
            record,
            planActionID: planActionID,
            withActionID: createdActionID
        )(kt)

        return createdActionID
    }
}

extension KeepTalkingWorkspaceActuator {
    /// The newest pending plan record established into the given context.
    @KeepTalkingOperation(.public)
    private static func workspacePlanRecord(
        _ database: any Database,
        for contextID: UUID
    ) async throws -> KeepTalkingWorkspacePlanRecord? {
        return try await KeepTalkingWorkspacePlanRecord.query(on: database)
            .filter(\.$context.$id == contextID)
            .sort(\.$updatedAt, .descending)
            .first()
    }

    /// Plan records whose context hasn't been established yet (`context IS NULL`).
    @KeepTalkingOperation(.public)
    private static func unestablishedWorkspacePlanRecords(
        _ database: any Database
    ) async throws -> [KeepTalkingWorkspacePlanRecord] {
        return try await KeepTalkingWorkspacePlanRecord.query(on: database)
            .filter(\.$context.$id == nil)
            .sort(\.$updatedAt, .descending)
            .all()
    }

    @KeepTalkingOperation(.public)
    private static func saveWorkspacePlanRecord(
        _ database: any Database,
        _ record: KeepTalkingWorkspacePlanRecord
    ) async throws {
        try await record.save(on: database)
    }

    @KeepTalkingOperation(.public)
    private static func deleteWorkspacePlanRecord(
        _ database: any Database,
        _ record: KeepTalkingWorkspacePlanRecord
    ) async throws {
        try await record.delete(on: database)
    }
}
