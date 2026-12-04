import FluentKit
import Foundation

/// Live messaging, attachment preparation/receipt, outbox, deletions, side notes, and threading domain.
public enum KeepTalkingMessagingActuator {
    // MARK: - Outgoing messages

    /// Saves a message locally, then schedules and attempts delivery to peers.
    @KeepTalkingOperation(.public)
    private static func send(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        in context: KeepTalkingContext,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        try await persistAndBroadcastMessage(
            text,
            preparedAttachments: [],
            in: context,
            sender: sender,
            type: type,
            agentTurnID: agentTurnID,
            emitLocalEnvelope: emitLocalEnvelope
        )(kt)
    }

    /// Convenience overload that resolves the target context by identifier.
    @KeepTalkingOperation(.public)
    private static func send(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        in contextID: UUID,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        try await send(
            text,
            in: try await outgoingMessageContext(kt, for: contextID),
            sender: sender,
            type: type,
            agentTurnID: agentTurnID,
            emitLocalEnvelope: emitLocalEnvelope
        )(kt)
    }

    /// Saves a message with attachments sourced from local files.
    @KeepTalkingOperation(.public)
    private static func send(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        attachments: [KeepTalkingLocalAttachmentInput],
        in context: KeepTalkingContext,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        let preparedAttachments = try await prepareLocalAttachments(attachments)(kt)
        try await persistAndBroadcastMessage(
            text,
            preparedAttachments: preparedAttachments,
            in: context,
            sender: sender,
            type: type,
            agentTurnID: agentTurnID,
            emitLocalEnvelope: emitLocalEnvelope
        )(kt)
    }

    /// Convenience overload that resolves the target context by identifier.
    @KeepTalkingOperation(.public)
    private static func send(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        attachments: [KeepTalkingLocalAttachmentInput],
        in contextID: UUID,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        try await send(
            text,
            attachments: attachments,
            in: try await outgoingMessageContext(kt, for: contextID),
            sender: sender,
            type: type,
            agentTurnID: agentTurnID,
            emitLocalEnvelope: emitLocalEnvelope
        )(kt)
    }

    /// Sends a message that attaches blobs already written to the local blob store.
    @KeepTalkingOperation(.public)
    private static func send(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        existingBlobs: [KeepTalkingExistingBlobReference],
        in context: KeepTalkingContext,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        let prepared = try await preparedAttachments(kt, from: existingBlobs)
        try await persistAndBroadcastMessage(
            text,
            preparedAttachments: prepared,
            in: context,
            sender: sender,
            type: type,
            agentTurnID: agentTurnID,
            emitLocalEnvelope: emitLocalEnvelope
        )(kt)
    }

    /// Convenience overload that resolves the target context by identifier.
    @KeepTalkingOperation(.public)
    private static func send(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        existingBlobs: [KeepTalkingExistingBlobReference],
        in contextID: UUID,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        try await send(
            text,
            existingBlobs: existingBlobs,
            in: try await outgoingMessageContext(kt, for: contextID),
            sender: sender,
            type: type,
            agentTurnID: agentTurnID,
            emitLocalEnvelope: emitLocalEnvelope
        )(kt)
    }

    // MARK: - Outgoing message pipeline

    /// Canonical local-first path after attachment preparation.
    @KeepTalkingOperation
    private static func persistAndBroadcastMessage(
        _ kt: KeepTalkingClientContext,
        _ text: String,
        preparedAttachments: [KeepTalkingPreparedAttachment],
        in context: KeepTalkingContext,
        sender: KeepTalkingContextMessage.Sender? = nil,
        type: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID? = nil,
        id: UUID? = nil,
        emitLocalEnvelope: Bool = false
    ) async throws {
        let contentByteCount = text.utf8.count
        guard contentByteCount <= KeepTalkingMessageLimits.maximumContentBytes else {
            throw KeepTalkingClientError.messageTooLarge(
                bytes: contentByteCount,
                limit: KeepTalkingMessageLimits.maximumContentBytes
            )
        }

        let database = kt.localStore.database
        let node = try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
        let persistedContext = try await KeepTalkingContextActuator.requireContext(
            try context.requireID()
        )(database)
        let sender = try sender ?? .node(node: node.requireID())

        let message = KeepTalkingContextMessage(
            id: id ?? UUID.v7(),
            context: persistedContext,
            sender: sender,
            content: text,
            type: type,
            agentTurnID: agentTurnID
        )
        if type == .message {
            let linkPreviews = await outgoingLinkPreviews(for: text)(kt)
            if !linkPreviews.isEmpty {
                message.linkPreviews = linkPreviews
            }
        }

        try await message.save(on: database)
        await adoptHeldLiveThread(kt, in: try persistedContext.requireID())
        let savedAttachments = try await persistOutgoingAttachments(
            preparedAttachments,
            in: persistedContext,
            parentMessage: message,
            sender: sender
        )(kt)
        if emitLocalEnvelope {
            kt.signals.envelopes.send(message)
            for attachment in savedAttachments {
                if let attachmentDTO = KeepTalkingContextAttachmentDTO(attachment) {
                    kt.signals.envelopes.send(attachmentDTO)
                }
            }
        }

        _ = try await KeepTalkingNodesActuator.ensureGroupChatSecret(
            for: persistedContext.requireID()
        )(kt)

        let messageID = try message.requireID()
        await enqueueOutboxEntry(
            contextMessage: message,
            context: persistedContext
        )(kt)
        do {
            try KeepTalkingTransferActuator.sendEnvelope(message)(kt)
            for attachment in savedAttachments {
                guard let attachmentDTO = KeepTalkingContextAttachmentDTO(attachment) else {
                    continue
                }
                try KeepTalkingTransferActuator.sendEnvelope(attachmentDTO)(kt)
            }
            await clearOutboxEntry(contextMessageID: messageID)(kt)
        } catch {
            kt.onLog?(
                "[client/send] initial transport push failed messageID=\(messageID.uuidString.lowercased()) error=\(error.localizedDescription) — left in outbox"
            )
        }
        guard message.type == .message else {
            return
        }

        let carriesAttachments = !savedAttachments.isEmpty
        Task {
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: persistedContext,
                message: message,
                carriesAttachments: carriesAttachments
            )(kt)
        }
    }

    /// The message is stored whether or not threading follows.
    static func adoptHeldLiveThread(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async {
        do {
            try await adoptHeldLiveThreadIfNeeded(in: contextID)(kt)
        } catch {
            kt.onLog?(
                "[kt/threads] adopting the held live thread failed context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
    }

    private static func outgoingMessageContext(
        _ kt: KeepTalkingClientContext,
        for contextID: UUID
    ) async throws -> KeepTalkingContext {
        try await KeepTalkingContextActuator.requireContext(contextID)(kt.localStore.database)
    }

    private static func preparedAttachments(
        _ kt: KeepTalkingClientContext,
        from references: [KeepTalkingExistingBlobReference]
    ) async throws -> [KeepTalkingPreparedAttachment] {
        guard !references.isEmpty else { return [] }
        let records = try await KeepTalkingTransferActuator.blobRecordsByBlobID(
            references.map(\.blobID)
        )(kt.localStore.database)
        return try references.map { reference in
            guard let record = records[reference.blobID] else {
                throw KeepTalkingBlobStoreError.blobNotFound(reference.blobID)
            }
            return KeepTalkingPreparedAttachment(
                blobID: reference.blobID,
                filename: reference.filename,
                mimeType: reference.mimeType,
                byteCount: record.byteCount
            )
        }
    }
}
