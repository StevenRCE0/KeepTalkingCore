import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    // MARK: - Public

    /// Deletes messages from a context, for every node in it.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func deleteMessages(
        _ kt: KeepTalkingClientContext,
        _ messageIDs: [UUID],
        in contextID: UUID,
        scope: KeepTalkingMessageDeletionScope = .messages
    ) async throws -> [UUID] {
        guard !messageIDs.isEmpty else { return [] }
        let db = kt.localStore.database
        var messages = try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$context.$id == contextID)
            .filter(\.$id ~~ messageIDs)
            .all()
        let agentTurnIDs =
            scope == .agentTurns ? Set(messages.compactMap(\.agentTurnID)) : []
        if !agentTurnIDs.isEmpty {
            let held = Set(messages.compactMap(\.id))
            messages += try await KeepTalkingContextMessage.query(on: db)
                .filter(\.$context.$id == contextID)
                .filter(\.$agentTurnID ~~ Array(agentTurnIDs))
                .all()
                .filter { $0.id.map { !held.contains($0) } ?? false }
        }
        let tombstones =
            messages
            .compactMap { message in
                message.id.map {
                    KeepTalkingMessageTombstone(messageID: $0, timestamp: message.timestamp)
                }
            }

        let fresh = try await mergeMessageDeletions(
            tombstones,
            contextID: contextID,
            overridingRefusal: true
        )(kt)
        guard !fresh.isEmpty else { return [] }

        try await applyLocalTurningPointMarkThreading(in: contextID)(kt)
        publishMessageDeletions(fresh, in: contextID)(kt)

        let notified = Set(messages.filter { $0.type == .message }.compactMap(\.id))
        let revoked = fresh.map(\.messageID).filter(notified.contains)
        if !revoked.isEmpty {
            Task {
                await KeepTalkingTransferActuator.sendContextWakeRevocationsIfNeeded(
                    in: contextID,
                    messageIDs: revoked
                )(kt)
            }
        }

        return fresh.map(\.messageID)
    }

    @KeepTalkingOperation(.public)
    private static func acceptsDeletion(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> Bool {
        try await KeepTalkingContextActuator.requireContext(contextID)(kt.database).acceptsDeletion
    }

    @KeepTalkingOperation(.public)
    private static func setAcceptsDeletion(
        _ kt: KeepTalkingClientContext,
        _ accepts: Bool,
        in contextID: UUID
    ) async throws {
        try await kt.messageDeletionGate.run(for: contextID) { [client = kt.client] in
            try await withKeepTalkingClient(client.context) { kt in
                let context = try await KeepTalkingContextActuator.requireContext(contextID)(kt.database)
                context.acceptDeletion = accepts
                try await context.save(on: kt.localStore.database)
            }
        }
    }

    @KeepTalkingOperation(.public)
    private static func messageDeletionSummary(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> KeepTalkingMessageDeletionSummary {
        let db = kt.localStore.database
        let tombstones = try await messageTombstones(in: contextID)(db)
        guard !tombstones.isEmpty else { return KeepTalkingMessageDeletionSummary() }
        let kept = try await heldMessageIDs(
            db,
            among: tombstones.map(\.messageID),
            in: contextID
        )

        return KeepTalkingMessageDeletionSummary(
            keptMessageIDs: kept,
            removed: tombstones.filter { !kept.contains($0.messageID) }
        )
    }

    // MARK: - Merge

    @discardableResult
    @KeepTalkingOperation
    private static func mergeMessageDeletions(
        _ kt: KeepTalkingClientContext,
        _ tombstones: [KeepTalkingMessageTombstone],
        contextID: UUID,
        overridingRefusal: Bool = false
    ) async throws -> [KeepTalkingMessageTombstone] {
        guard !tombstones.isEmpty else { return [] }

        return try await kt.messageDeletionGate.run(for: contextID) { [client = kt.client] in
            try await client.threadingGate.run(for: contextID) { [client = kt.client] in
                try await withKeepTalkingClient(client.context) { kt in
                    try await applyMessageDeletions(
                        kt,
                        tombstones,
                        contextID: contextID,
                        overridingRefusal: overridingRefusal
                    )
                }
            }
        }
    }

    private static func applyMessageDeletions(
        _ kt: KeepTalkingClientContext,
        _ tombstones: [KeepTalkingMessageTombstone],
        contextID: UUID,
        overridingRefusal: Bool
    ) async throws -> [KeepTalkingMessageTombstone] {
        let outcome = try await kt.localStore.database.transaction {
            db -> MessageDeletionOutcome? in
            guard let context = try await KeepTalkingContext.find(contextID, on: db) else {
                return nil
            }
            var held = context.deletedMessages ?? []
            var known = Set(held.map(\.messageID))
            var fresh: [KeepTalkingMessageTombstone] = []
            for tombstone in tombstones where known.insert(tombstone.messageID).inserted {
                fresh.append(tombstone)
            }
            let applied = overridingRefusal ? tombstones : fresh
            guard !applied.isEmpty else { return nil }

            if !fresh.isEmpty {
                held.append(contentsOf: fresh)
                context.deletedMessages = held.sorted { $0.pageKey < $1.pageKey }
                try await context.save(on: db)
            }

            var outcome = MessageDeletionOutcome(fresh: applied)
            let appliedIDs = applied.map(\.messageID)
            if overridingRefusal || context.acceptsDeletion {
                try await removeMessages(
                    db,
                    Set(appliedIDs),
                    in: context,
                    outcome: &outcome
                )
            } else {
                outcome.keptMessageIDs = try await heldMessageIDs(
                    db,
                    among: appliedIDs,
                    in: contextID
                )
            }
            return outcome
        }
        guard let outcome else { return [] }

        let freshIDs = outcome.fresh.map(\.messageID)
            .filter { !outcome.keptMessageIDs.contains($0) }
        discardOrphanAttachments(forParentMessageIDs: freshIDs)(kt)
        for threadID in outcome.deletedThreadIDs {
            await KeepTalkingWorkspaceActuator.sealThreadWorkspace(threadID)(kt)
        }
        let prunedBlobIDs = try await KeepTalkingTransferActuator.pruneStrayBlobs(
            among: outcome.blobIDs,
            blobStore: kt.blobStore
        )(kt.localStore.database)

        if outcome.threadsChanged {
            kt.signals.threadChanges.send(contextID)
        }
        if !outcome.removedMessageIDs.isEmpty {
            kt.signals.semanticIndexReconciliations.send(contextID)
        }
        kt.signals.messageDeletions.send(
            KeepTalkingMessageDeletion(
                contextID: contextID,
                messageIDs: freshIDs,
                keptMessageIDs: outcome.fresh.map(\.messageID)
                    .filter(outcome.keptMessageIDs.contains),
                prunedBlobIDs: prunedBlobIDs
            )
        )
        kt.onLog?(
            "[delete] context=\(contextID.uuidString.lowercased()) tombstoned=\(outcome.fresh.count) kept=\(outcome.keptMessageIDs.count) removed=\(outcome.removedMessageIDs.count) threadsDeleted=\(outcome.deletedThreadIDs.count) blobsPruned=\(prunedBlobIDs.count)"
        )
        return outcome.fresh
    }

    private struct MessageDeletionOutcome: Sendable {
        let fresh: [KeepTalkingMessageTombstone]
        var removedMessageIDs: [UUID] = []
        var keptMessageIDs: Set<UUID> = []
        var blobIDs: Set<String> = []
        var deletedThreadIDs: [UUID] = []
        var threadsChanged = false
    }

    private static func removeMessages(
        _ db: any Database,
        _ doomed: Set<UUID>,
        in context: KeepTalkingContext,
        outcome: inout MessageDeletionOutcome
    ) async throws {
        let contextID = try context.requireID()
        let messages = try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$context.$id == contextID)
            .all()
            .sortedForSync()
        let removed = messages.compactMap(\.id).filter(doomed.contains)
        guard !removed.isEmpty else { return }
        outcome.removedMessageIDs = removed

        outcome.blobIDs = Set(
            try await KeepTalkingContextAttachment.query(on: db)
                .filter(\.$parentMessage.$id ~~ removed)
                .all(\.$blobID)
        )

        let threads = try await KeepTalkingThread.query(on: db)
            .filter(\.$context.$id == contextID)
            .all()
        try await shrinkThreadBoundaries(
            db,
            threads,
            around: doomed,
            in: messages,
            outcome: &outcome
        )

        if var consumed = context.consumedMarks {
            let before = consumed.count
            consumed.removeAll(where: doomed.contains)
            if consumed.count != before {
                context.consumedMarks = consumed
                try await context.save(on: db)
            }
        }

        try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$id ~~ removed)
            .delete()
    }

    private static func shrinkThreadBoundaries(
        _ db: any Database,
        _ threads: [KeepTalkingThread],
        around doomed: Set<UUID>,
        in messages: [KeepTalkingContextMessage],
        outcome: inout MessageDeletionOutcome
    ) async throws {
        var position: [UUID: Int] = [:]
        for (index, message) in messages.enumerated() {
            if let id = message.id { position[id] = index }
        }
        func survives(_ index: Int) -> Bool {
            guard let id = messages[index].id else { return true }
            return !doomed.contains(id)
        }

        var emptied: [(thread: KeepTalkingThread, start: Int)] = []
        var kept: [KeepTalkingThread] = []
        for thread in threads {
            guard
                let startID = thread.$startMessage.id,
                let start = position[startID]
            else {
                kept.append(thread)
                continue
            }
            let isLive = thread.state == .contextMain
            let end: Int
            if isLive {
                end = messages.count - 1
            } else if let endID = thread.$endMessage.id, let index = position[endID] {
                end = index
            } else {
                kept.append(thread)
                continue
            }
            guard start <= end else {
                kept.append(thread)
                continue
            }

            let startDoomed = !survives(start)
            let endDoomed = !isLive && !survives(end)
            let strippedChitterChatter = thread.chitterChatter.filter { !doomed.contains($0) }
            let chitterChatterChanged = strippedChitterChatter.count != thread.chitterChatter.count

            guard startDoomed || endDoomed || chitterChatterChanged else {
                kept.append(thread)
                continue
            }
            guard let newStart = (start...end).first(where: survives) else {
                emptied.append((thread, start))
                continue
            }
            thread.$startMessage.id = messages[newStart].id
            if !isLive, let newEnd = (start...end).last(where: survives) {
                thread.$endMessage.id = messages[newEnd].id
            }
            thread.chitterChatter = strippedChitterChatter
            try await thread.save(on: db)
            kept.append(thread)
            outcome.threadsChanged = true
        }

        for (thread, start) in emptied {
            if thread.state == .contextMain,
                let lastSurviving = (0..<start).last(where: survives),
                let predecessor = kept.first(where: {
                    $0.state == .stored
                        && $0.$endMessage.id == messages[lastSurviving].id
                })
            {
                predecessor.$endMessage.id = nil
                predecessor.state = .contextMain
                try await predecessor.save(on: db)
            }
            if let threadID = thread.id {
                outcome.deletedThreadIDs.append(threadID)
            }
            try await thread.delete(on: db)
            outcome.threadsChanged = true
        }
    }

    // MARK: - Reads

    @KeepTalkingOperation(.public)
    private static func messageTombstones(
        _ database: any Database,
        in contextID: UUID
    ) async throws -> [KeepTalkingMessageTombstone] {
        try await KeepTalkingContext.find(contextID, on: database)?.deletedMessages ?? []
    }

    private static func heldMessageIDs(
        _ database: any Database,
        among messageIDs: [UUID],
        in contextID: UUID
    ) async throws -> Set<UUID> {
        Set(
            try await KeepTalkingContextMessage.query(on: database)
                .filter(\.$context.$id == contextID)
                .filter(\.$id ~~ messageIDs)
                .all(\.$id)
        )
    }

    @KeepTalkingOperation
    private static func deletedMessageIDs(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> Set<UUID> {
        Set(try await messageTombstones(in: contextID)(kt.database).map(\.messageID))
    }

    @KeepTalkingOperation
    private static func messageDeletionDigest(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> Data {
        try await messageDeletionSet(kt, in: contextID).localDigest()
    }

    static func messageDeletionSet(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) -> KeepTalkingSyncSet<KeepTalkingMessageTombstone, KeepTalkingContextSyncPageKey> {
        KeepTalkingSyncSet(
            items: { try await messageTombstones(in: contextID)(kt.database) },
            cursor: { $0.pageKey },
            digest: { KeepTalkingMessageDeletionDigest.digest(of: $0) },
            merge: { _ = try await mergeMessageDeletions($0, contextID: contextID)(kt) },
            send: { tombstones in
                do {
                    try KeepTalkingTransferActuator.sendEnvelope(
                        KeepTalkingContextSyncEnvelope.messageDeletionsPush(
                            KeepTalkingContextSyncMessageDeletionsPush(
                                context: contextID,
                                origin: kt.config.node,
                                tombstones: tombstones
                            )
                        )
                    )(kt)
                } catch {
                    kt.onLog?(
                        "[delete] push failed context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )
                }
            }
        )
    }

    // MARK: - Push

    @KeepTalkingOperation
    private static func publishMessageDeletions(
        _ kt: KeepTalkingClientContext,
        _ tombstones: [KeepTalkingMessageTombstone],
        in contextID: UUID
    ) {
        messageDeletionSet(kt, in: contextID).publish(tombstones)
    }
}
