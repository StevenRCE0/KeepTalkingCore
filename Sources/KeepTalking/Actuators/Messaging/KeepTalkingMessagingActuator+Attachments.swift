import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    @KeepTalkingOperation
    private static func prepareLocalAttachments(
        _ kt: KeepTalkingClientContext,
        _ attachments: [KeepTalkingLocalAttachmentInput]
    ) async throws -> [KeepTalkingPreparedAttachment] {
        guard !attachments.isEmpty else {
            return []
        }
        var prepared: [KeepTalkingPreparedAttachment] = []
        prepared.reserveCapacity(attachments.count)

        for attachmentInput in attachments {
            let data = try Data(contentsOf: attachmentInput.sourceURL)
            let blobID = KeepTalkingTransferActuator.hexDigest(for: data)
            let filename = resolvedAttachmentFilename(attachmentInput)
            let mimeType = resolvedAttachmentMimeType(attachmentInput, filename: filename)
            let pathExtension = resolvedAttachmentPathExtension(
                attachmentInput,
                filename: filename
            )
            let stored = try kt.blobStore.put(
                data: data,
                blobID: blobID,
                pathExtension: pathExtension
            )

            try await KeepTalkingTransferActuator.upsertBlobRecord(
                blobID: blobID,
                relativePath: stored.relativePath,
                availability: .ready,
                mimeType: mimeType,
                byteCount: data.count,
                receivedBytes: data.count
            )(kt)

            prepared.append(
                KeepTalkingPreparedAttachment(
                    blobID: blobID,
                    filename: filename,
                    mimeType: mimeType,
                    byteCount: data.count
                )
            )
        }

        return prepared
    }

    @KeepTalkingOperation
    private static func persistOutgoingAttachments(
        _ kt: KeepTalkingClientContext,
        _ attachments: [KeepTalkingPreparedAttachment],
        in context: KeepTalkingContext,
        parentMessage: KeepTalkingContextMessage,
        sender: KeepTalkingContextMessage.Sender
    ) async throws -> [KeepTalkingContextAttachment] {
        guard !attachments.isEmpty else {
            return []
        }
        let database = kt.localStore.database

        var saved: [KeepTalkingContextAttachment] = []
        saved.reserveCapacity(attachments.count)
        let blobRecords = try await KeepTalkingTransferActuator.blobRecordsByBlobID(
            attachments.map(\.blobID)
        )(database)

        for (index, attachmentInput) in attachments.enumerated() {
            let attachment = KeepTalkingContextAttachment(
                context: context,
                parentMessageID: parentMessage.id,
                sender: sender,
                blobID: attachmentInput.blobID,
                filename: attachmentInput.filename,
                mimeType: attachmentInput.mimeType,
                byteCount: attachmentInput.byteCount,
                createdAt: parentMessage.timestamp,
                sortIndex: index,
                metadata: .init()
            )

            if let blobRecord = blobRecords[attachmentInput.blobID],
                let data = try? kt.blobStore.read(
                    relativePath: blobRecord.relativePath,
                    blobID: attachmentInput.blobID
                )
            {
                attachment.metadata = derivedAttachmentMetadata(
                    for: data,
                    mimeType: attachmentInput.mimeType,
                    filename: attachmentInput.filename
                )
            }
            try await attachment.save(on: database)
            saved.append(attachment)
        }

        return saved
    }

    @discardableResult
    @KeepTalkingOperation
    private static func summonContextAttachments(
        _ kt: KeepTalkingClientContext,
        _ inputs: [KeepTalkingLocalAttachmentInput],
        in contextID: UUID,
        sender: KeepTalkingContextMessage.Sender? = nil
    ) async throws -> [KeepTalkingContextAttachment] {
        guard !inputs.isEmpty else { return [] }
        let database = kt.localStore.database
        guard let context = try await KeepTalkingContext.find(contextID, on: database) else {
            kt.onLog?(
                "[io/summon] context \(contextID.uuidString.prefix(8)) not found — skipped \(inputs.count) output(s)"
            )

            return []
        }
        let node = try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
        let resolvedSender = try sender ?? .node(node: node.requireID())
        let prepared = try await prepareLocalAttachments(inputs)(kt)
        let blobRecords = try await KeepTalkingTransferActuator.blobRecordsByBlobID(
            prepared.map(\.blobID)
        )(database)

        let summary = prepared.enumerated().map { index, input in
            "\(index + 1). \(input.filename) (\(input.byteCount) bytes)"
        }.joined(separator: "\n")
        let message = KeepTalkingContextMessage(
            context: context,
            sender: resolvedSender,
            content: summary,
            type: .message
        )
        try await message.save(on: database)
        let parentMessageID = try message.requireID()

        var saved: [KeepTalkingContextAttachment] = []
        saved.reserveCapacity(prepared.count)
        for (index, attachmentInput) in prepared.enumerated() {
            let attachment = KeepTalkingContextAttachment(
                context: context,
                parentMessageID: parentMessageID,
                sender: resolvedSender,
                blobID: attachmentInput.blobID,
                filename: attachmentInput.filename,
                mimeType: attachmentInput.mimeType,
                byteCount: attachmentInput.byteCount,
                createdAt: message.timestamp,
                sortIndex: index,
                metadata: .init()
            )
            if let blobRecord = blobRecords[attachmentInput.blobID],
                let data = try? kt.blobStore.read(
                    relativePath: blobRecord.relativePath,
                    blobID: attachmentInput.blobID
                )
            {
                attachment.metadata = derivedAttachmentMetadata(
                    for: data,
                    mimeType: attachmentInput.mimeType,
                    filename: attachmentInput.filename
                )
            }
            try await attachment.save(on: database)
            saved.append(attachment)
        }

        await enqueueOutboxEntry(contextMessage: message, context: context)(kt)
        do {
            try KeepTalkingTransferActuator.sendEnvelope(message)(kt)
            for attachment in saved {
                if let dto = KeepTalkingContextAttachmentDTO(attachment) {
                    try KeepTalkingTransferActuator.sendEnvelope(dto)(kt)
                }
            }
            await clearOutboxEntry(contextMessageID: parentMessageID)(kt)
        } catch {
            kt.onLog?(
                "[io/summon] transport push failed messageID=\(parentMessageID.uuidString.lowercased()) error=\(error.localizedDescription) — left in outbox"
            )
        }
        kt.onLog?(
            "[io/summon] context=\(contextID.uuidString.prefix(8)) summoned=\(saved.count) attachment(s) on carrier message=\(parentMessageID.uuidString.prefix(8))"
        )
        return saved
    }

    private static func resolvedAttachmentFilename(
        _ attachmentInput: KeepTalkingLocalAttachmentInput
    ) -> String {
        let filename = attachmentInput.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let filename, !filename.isEmpty {
            return filename
        }
        return attachmentInput.sourceURL.lastPathComponent
    }

    private static func resolvedAttachmentPathExtension(
        _ attachmentInput: KeepTalkingLocalAttachmentInput,
        filename: String
    ) -> String? {
        let explicitExtension = attachmentInput.sourceURL.pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitExtension.isEmpty {
            return explicitExtension
        }

        let fallbackExtension = URL(fileURLWithPath: filename).pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return fallbackExtension.isEmpty ? nil : fallbackExtension
    }

    private static func resolvedAttachmentMimeType(
        _ attachmentInput: KeepTalkingLocalAttachmentInput,
        filename: String
    ) -> String {
        if let mimeType = attachmentInput.mimeType?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ), !mimeType.isEmpty {
            return mimeType
        }

        return MIMEType.inferredMIMEType(
            forFileAt: attachmentInput.sourceURL,
            filename: filename,
            explicit: attachmentInput.mimeType
        )
    }

    private static func derivedAttachmentMetadata(
        for data: Data,
        mimeType: String,
        filename: String
    ) -> KeepTalkingContextAttachmentMetadata {
        let pathExtension = URL(fileURLWithPath: filename).pathExtension.lowercased()
        let textPreview = textPreviewIfAvailable(
            from: data,
            mimeType: mimeType,
            pathExtension: pathExtension
        )
        return KeepTalkingContextAttachmentMetadata(textPreview: textPreview)
    }

    private static func textPreviewIfAvailable(
        from data: Data,
        mimeType: String,
        pathExtension: String
    ) -> String? {
        let knownTextExtensions: Set<String> = [
            "c", "cpp", "css", "csv", "go", "h", "hpp", "html", "java",
            "js", "json", "log", "md", "mjs", "py", "sh", "sql",
            "svelte", "swift", "toml", "ts", "txt", "xml", "yaml",
            "yml",
        ]
        let isTextLike =
            mimeType.hasPrefix("text/")
            || mimeType == "application/json"
            || mimeType == "application/xml"
            || knownTextExtensions.contains(pathExtension)

        guard isTextLike else {
            return nil
        }

        let preview = String(decoding: data.prefix(4_000), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return preview.isEmpty ? nil : preview
    }

    static func replaceContinuationStatesIfNeeded(
        _ kt: KeepTalkingClientContext,
        _ messages: [KeepTalkingContextMessage]
    ) async {
        let candidates = messages.compactMap {
            msg -> (UUID, KeepTalkingContextMessage.AgentTurnContinuationState)? in
            guard let id = msg.id,
                case .agentTurnContinuation(_, _, _, _, _, let state) = msg.type,
                state != .pending
            else { return nil }
            return (id, state)
        }
        guard !candidates.isEmpty else { return }

        let candidateIDs = candidates.map(\.0)
        let existing =
            (try? await KeepTalkingContextMessage.query(on: kt.localStore.database)
                .filter(\.$id ~~ candidateIDs)
                .all()) ?? []

        for existing in existing {
            guard let id = existing.id,
                case .agentTurnContinuation(
                    let toolCallID, let actionID, let targetNodeID, let kind, let payload,
                    let currentState) = existing.type,
                currentState == .pending,
                let newState = candidates.first(where: { $0.0 == id })?.1
            else { continue }

            existing.type = .agentTurnContinuation(
                toolCallID: toolCallID,
                actionID: actionID,
                targetNodeID: targetNodeID,
                kind: kind,
                encryptedPayload: payload,
                state: newState
            )
            try? await existing.save(on: kt.localStore.database)
            kt.signals.envelopes.send(existing)
        }
    }
}

extension KeepTalkingMessagingActuator {
    /// The store's key for each of `ids` that exists in `contextID`.
    @KeepTalkingOperation(.public)
    private static func messageKeys(
        _ database: any Database,
        for ids: some Collection<UUID> & Sendable,
        in contextID: UUID
    ) async throws -> [UUID: KeepTalkingMessageKey] {
        return try await MessageRangeReader.keys(
            forIDs: ids,
            in: contextID,
            on: MessageRangeReader.sql(database)
        )
    }

    /// Up to `limit` keys from `range`, walking from the edge `direction`
    /// starts at, in that direction's order.
    @KeepTalkingOperation(.public)
    private static func messageKeys(
        _ database: any Database,
        in contextID: UUID,
        range: KeepTalkingMessageRange = .all,
        direction: KeepTalkingMessagePageDirection = .forward,
        limit: Int
    ) async throws -> [KeepTalkingMessageKey] {
        return try await MessageRangeReader.keys(
            in: contextID,
            range: range,
            direction: direction,
            limit: limit,
            on: MessageRangeReader.sql(database)
        )
    }

    /// Up to `limit` messages from `range`, taken from its newest edge for
    /// `.backward` or its oldest for `.forward`, returned oldest first.
    @KeepTalkingOperation(.public)
    private static func messagePage(
        _ database: any Database,
        in contextID: UUID,
        range: KeepTalkingMessageRange = .all,
        direction: KeepTalkingMessagePageDirection,
        limit: Int,
        attachments: KeepTalkingMessagePageAttachments = .rows,
        counting: KeepTalkingMessagePageCounting = .allRows
    ) async throws -> KeepTalkingMessagePage {
        let sql = try MessageRangeReader.sql(database)
        let (walked, hasMore) = try await MessageRangeReader.pageKeys(
            in: contextID,
            range: range,
            direction: direction,
            limit: limit,
            counting: counting,
            on: sql
        )
        let keys = direction == .backward ? Array(walked.reversed()) : walked
        var page = try await MessageRangeReader.rows(for: keys, attachments: attachments, on: database)
        page.hasMore = hasMore
        return page
    }

    /// The messages among `ids` that exist in `contextID`, oldest first.
    @KeepTalkingOperation(.public)
    private static func messages(
        _ database: any Database,
        withIDs ids: some Collection<UUID> & Sendable,
        in contextID: UUID,
        attachments: KeepTalkingMessagePageAttachments = .rows
    ) async throws -> KeepTalkingMessagePage {
        let keys = try await messageKeys(for: ids, in: contextID)(database).values.sorted()
        return try await MessageRangeReader.rows(for: keys, attachments: attachments, on: database)
    }

    @KeepTalkingOperation(.public)
    private static func messageCount(
        _ database: any Database,
        in contextID: UUID,
        range: KeepTalkingMessageRange = .all
    ) async throws -> Int {
        return try await MessageRangeReader.count(
            in: contextID,
            range: range,
            on: MessageRangeReader.sql(database)
        )
    }

    /// The key of the row `offset` rows into `range`, oldest first.
    @KeepTalkingOperation(.public)
    private static func messageKey(
        _ database: any Database,
        atOffset offset: Int,
        in contextID: UUID,
        range: KeepTalkingMessageRange = .all
    ) async throws -> KeepTalkingMessageKey? {
        return try await MessageRangeReader.key(
            atOffset: offset,
            in: contextID,
            range: range,
            on: MessageRangeReader.sql(database)
        )
    }

    /// Every row's id, projected in SQL — the rows themselves are never loaded.
    @KeepTalkingOperation(.public)
    private static func allIDs<M: Model>(
        _ database: any Database,
        of model: M.Type
    ) async throws -> [UUID] where M.IDValue == UUID {
        return try await M.query(on: database).all(\._$id).compactMap { $0 }
    }
}
