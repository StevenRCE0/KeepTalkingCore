import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    @discardableResult
    @KeepTalkingOperation
    private static func handleIncomingMessage(
        _ kt: any KeepTalkingReceivingContext,
        _ message: KeepTalkingContextMessage
    ) async throws -> Bool {
        let applied = try await saveIncomingMessages(
            [message],
            in: message.$context.id
        )(kt)
        if applied {
            await adoptHeldLiveThread(kt, in: message.$context.id)
        }
        if let messageID = message.id {
            try await flushOrphanAttachments(kt, forParentMessageID: messageID)
        }

        return applied
    }

    @discardableResult
    @KeepTalkingOperation
    private static func handleIncomingAttachment(
        _ kt: any KeepTalkingReceivingContext,
        _ attachment: KeepTalkingContextAttachmentDTO
    ) async throws -> Bool {
        let savedAttachments = try await saveIncomingAttachments([attachment])(kt)
        guard !savedAttachments.isEmpty else {
            return false
        }
        try await KeepTalkingTransferActuator.requestAttachmentBlobsIfNeeded(
            for: savedAttachments,
            in: attachment.contextID
        )(kt)

        return true
    }

    @discardableResult
    @KeepTalkingOperation
    private static func saveIncomingMessages(
        _ kt: any KeepTalkingReceivingContext,
        _ messages: [KeepTalkingContextMessage],
        in contextID: UUID
    ) async throws -> Bool {
        guard !messages.isEmpty else {
            return false
        }
        await replaceContinuationStatesIfNeeded(kt, messages)

        let applied = try await storeIncomingMessages(
            messages,
            in: contextID,
            localNodeID: kt.config.node
        )(kt.database)
        for message in messages {
            guard case .agentTurnContinuation(_, _, _, _, _, .pending) = message.type else { continue }
            kt.actionRuns.follow(message)
            _ = await KeepTalkingActionsActuator.continuationCallParameters(for: message)(kt)
        }
        return applied
    }

    /// The client-free part of `saveIncomingMessages`, so a process holding
    /// only the store can land a pushed message identically.
    @KeepTalkingOperation(.public)
    private static func storeIncomingMessages(
        _ database: any Database,
        _ messages: [KeepTalkingContextMessage],
        in contextID: UUID,
        localNodeID: UUID
    ) async throws -> Bool {
        let deleted = Set(
            try await messageTombstones(in: contextID)(database).map(\.messageID)
        )
        let newMessages = try await filterNewMessages(database, messages).filter { message in
            message.id.map { !deleted.contains($0) } ?? true
        }
        guard !newMessages.isEmpty else {
            return false
        }

        let persistedContext = try await KeepTalkingContextActuator.requireContext(
            contextID
        )(database)
        let resolvedContextID = try persistedContext.requireID()

        for sender in Set(newMessages.map(\.sender)) {
            try await ensureSenderRelation(database, for: sender, localNodeID: localNodeID)
        }

        try await database.transaction { db in
            for message in newMessages {
                message.$context.id = resolvedContextID
                message.$context.value = persistedContext
                do {
                    try await message.create(on: db)
                } catch {
                    let id = message.id
                    let exists =
                        try await KeepTalkingContextMessage.query(on: db)
                        .filter(\.$id == (id ?? UUID()))
                        .count() > 0
                    guard exists else { throw error }
                }
            }
        }

        return true
    }

    @KeepTalkingOperation
    private static func saveIncomingAttachments(
        _ kt: any KeepTalkingReceivingContext,
        _ attachments: [KeepTalkingContextAttachmentDTO]
    ) async throws -> [KeepTalkingContextAttachment] {
        guard !attachments.isEmpty else {
            return []
        }
        let database = kt.database
        var deletedByContext: [UUID: Set<UUID>] = [:]
        for contextID in Set(attachments.map(\.contextID)) {
            deletedByContext[contextID] = try await deletedMessageIDs(
                in: contextID
            )(kt)
        }
        let newAttachments = try await filterNewAttachmentDTOs(kt, attachments)
            .filter { attachment in
                guard let parentMessageID = attachment.parentMessageID else { return true }
                return deletedByContext[attachment.contextID]?.contains(parentMessageID) != true
            }
        guard !newAttachments.isEmpty else {
            return []
        }

        let parentMessageIDs = Array(Set(newAttachments.compactMap(\.parentMessageID)))
        let parentMessages =
            parentMessageIDs.isEmpty
            ? []
            : try await KeepTalkingContextMessage.query(on: database)
                .filter(\.$id ~~ parentMessageIDs)
                .all()

        var parentMessagesByID: [UUID: KeepTalkingContextMessage] = [:]
        for parentMessage in parentMessages {
            guard let messageID = parentMessage.id else {
                continue
            }
            parentMessagesByID[messageID] = parentMessage
        }
        var contextsByID: [UUID: KeepTalkingContext] = [:]
        var savedAttachments: [KeepTalkingContextAttachment] = []

        for attachment in newAttachments {
            if let parentMessageID = attachment.parentMessageID {
                guard let parentMessage = parentMessagesByID[parentMessageID] else {
                    bufferOrphanAttachment(kt, attachment)
                    kt.debug(
                        "buffered orphan attachment dto pending parent message attachment=\(attachment.id.uuidString.lowercased()) parent=\(parentMessageID.uuidString.lowercased())"
                    )
                    continue
                }
                let parentContextID = parentMessage.$context.id
                guard parentContextID == attachment.contextID else {
                    kt.debug(
                        "ignored attachment dto context mismatch attachment=\(attachment.id.uuidString.lowercased()) parent=\(parentMessageID.uuidString.lowercased())"
                    )
                    continue
                }

                let persistedContext: KeepTalkingContext
                if let existing = contextsByID[parentContextID] {
                    persistedContext = existing
                } else {
                    let context = try await KeepTalkingContextActuator.requireContext(
                        parentContextID
                    )(database)
                    contextsByID[parentContextID] = context
                    persistedContext = context
                }

                let model = attachment.makeModel(
                    in: persistedContext,
                    parentMessage: parentMessage
                )
                guard try await createAttachmentToleratingDuplicate(database, model) else {
                    continue
                }
                try await ensureSenderRelation(
                    database,
                    for: model.sender,
                    localNodeID: kt.config.node
                )
                try await KeepTalkingTransferActuator.ensureBlobRecordPlaceholder(for: model)(kt)
                savedAttachments.append(model)
                continue
            }

            guard let sender = attachment.sender else {
                kt.debug(
                    "ignored parentless attachment dto missing sender attachment=\(attachment.id.uuidString.lowercased())"
                )
                continue
            }
            let persistedContext: KeepTalkingContext
            if let existing = contextsByID[attachment.contextID] {
                persistedContext = existing
            } else {
                let context = try await KeepTalkingContextActuator.requireContext(
                    attachment.contextID
                )(database)
                contextsByID[attachment.contextID] = context
                persistedContext = context
            }
            guard let model = attachment.makeParentlessModel(in: persistedContext) else {
                continue
            }
            guard try await createAttachmentToleratingDuplicate(database, model) else {
                continue
            }
            try await ensureSenderRelation(
                database,
                for: sender,
                localNodeID: kt.config.node
            )
            try await KeepTalkingTransferActuator.ensureBlobRecordPlaceholder(for: model)(kt)
            savedAttachments.append(model)
        }
        return savedAttachments
    }

    private static func createAttachmentToleratingDuplicate(
        _ database: any Database,
        _ model: KeepTalkingContextAttachment
    ) async throws -> Bool {
        do {
            try await model.create(on: database)
            return true
        } catch {
            let exists =
                try await KeepTalkingContextAttachment.query(on: database)
                .filter(\.$id == (model.id ?? UUID()))
                .count() > 0
            guard exists else { throw error }
            return false
        }
    }

    // MARK: - Orphan attachment buffering

    private static let maxOrphanAttachmentsPerParent = 64

    private static func bufferOrphanAttachment(
        _ kt: any KeepTalkingReceivingContext,
        _ attachment: KeepTalkingContextAttachmentDTO
    ) {
        guard let parentMessageID = attachment.parentMessageID else { return }
        kt.orphanAttachments.withLockedValue { map in
            var parked = map[parentMessageID] ?? []
            guard !parked.contains(where: { $0.id == attachment.id }) else { return }
            if parked.count >= maxOrphanAttachmentsPerParent {
                parked.removeFirst(parked.count - maxOrphanAttachmentsPerParent + 1)
            }
            parked.append(attachment)
            map.set(parked, forKey: parentMessageID)
        }
    }

    @KeepTalkingOperation
    private static func discardOrphanAttachments(
        _ kt: any KeepTalkingReceivingContext,
        forParentMessageIDs parentMessageIDs: [UUID]
    ) {
        kt.orphanAttachments.withLockedValue { map in
            for parentMessageID in parentMessageIDs {
                map.removeValue(forKey: parentMessageID)
            }
        }
    }

    private static func flushOrphanAttachments(
        _ kt: any KeepTalkingReceivingContext,
        forParentMessageID parentMessageID: UUID
    ) async throws {
        let parked = kt.orphanAttachments.withLockedValue {
            $0.removeValue(forKey: parentMessageID) ?? []
        }
        guard !parked.isEmpty else { return }

        let savedAttachments = try await saveIncomingAttachments(parked)(kt)
        guard !savedAttachments.isEmpty else { return }
        try await KeepTalkingTransferActuator.requestAttachmentBlobsIfNeeded(
            for: savedAttachments,
            in: parked[0].contextID
        )(kt)
    }

    private static func filterNewMessages(
        _ database: any Database,
        _ messages: [KeepTalkingContextMessage]
    ) async throws -> [KeepTalkingContextMessage] {
        var seen = Set<UUID>()
        var uniqueMessages: [KeepTalkingContextMessage] = []
        var identifiedMessages: [UUID] = []

        for message in messages {
            guard let messageID = message.id else {
                uniqueMessages.append(message)
                continue
            }
            guard seen.insert(messageID).inserted else {
                continue
            }
            uniqueMessages.append(message)
            identifiedMessages.append(messageID)
        }

        guard !identifiedMessages.isEmpty else {
            return uniqueMessages
        }

        let existingIDs = Set(
            try await KeepTalkingContextMessage.query(on: database)
                .filter(\.$id ~~ identifiedMessages)
                .all()
                .compactMap(\.id)
        )

        return uniqueMessages.filter { message in
            guard let messageID = message.id else {
                return true
            }
            return !existingIDs.contains(messageID)
        }
    }

    private static func filterNewAttachmentDTOs(
        _ kt: any KeepTalkingReceivingContext,
        _ attachments: [KeepTalkingContextAttachmentDTO]
    ) async throws -> [KeepTalkingContextAttachmentDTO] {
        var seen = Set<UUID>()
        var uniqueAttachments: [KeepTalkingContextAttachmentDTO] = []
        var identifiedAttachments: [UUID] = []

        for attachment in attachments {
            let attachmentID = attachment.id
            guard seen.insert(attachmentID).inserted else {
                continue
            }
            uniqueAttachments.append(attachment)
            identifiedAttachments.append(attachmentID)
        }

        guard !identifiedAttachments.isEmpty else {
            return uniqueAttachments
        }

        let existingIDs = Set(
            try await KeepTalkingContextAttachment.query(on: kt.database)
                .filter(\.$id ~~ identifiedAttachments)
                .all()
                .compactMap(\.id)
        )

        return uniqueAttachments.filter { attachment in
            !existingIDs.contains(attachment.id)
        }
    }

    private static func ensureSenderRelation(
        _ database: any Database,
        for sender: KeepTalkingContextMessage.Sender,
        localNodeID: UUID
    ) async throws {
        let node = try await KeepTalkingNode.findOrCreate(localNodeID, on: database)

        guard case .node(let nodeID) = sender, nodeID != localNodeID else {
            return
        }

        try await KeepTalkingNode.findOrCreate(nodeID, on: database)
        try await KeepTalkingNodeRelation.firstOrCreate(
            from: try node.requireID(),
            to: nodeID,
            initial: .seen,
            on: database
        )
    }
}
