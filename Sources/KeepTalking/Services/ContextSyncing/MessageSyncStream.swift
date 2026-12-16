import FluentKit
import Foundation

/// One context's messages indexed for sync — the message-stream counterpart to
/// `KeepTalkingVoiceTranscriptSyncSnapshot`. Builds per-sender metadata and serves
/// the tail/chunk slices the reconcile asks for, plus the attachments that ride
/// along with returned messages.
public struct KeepTalkingContextSyncSnapshot: Sendable, KeepTalkingContextSyncStream {
    public let context: UUID
    public let summary: KeepTalkingContextSyncMetadata

    private let messagesBySender: [KeepTalkingContextMessage.Sender: [KeepTalkingContextMessage]]
    private let attachmentsByMessageID: [UUID: [KeepTalkingContextAttachmentDTO]]

    public init(
        context: UUID,
        messages: [KeepTalkingContextMessage],
        attachments: [KeepTalkingContextAttachment],
        chunkSize: Int = KeepTalkingContextSyncMetadata.defaultChunkSize
    ) {
        self.context = context
        let summary = KeepTalkingContext.buildSyncMetadata(
            from: messages,
            chunkSize: chunkSize
        )
        self.summary = summary
        self.messagesBySender = Dictionary(
            grouping: messages,
            by: \.sender
        ).mapValues { $0.sortedForSync() }
        let messageAttachments = attachments.compactMap {
            attachment
                -> (UUID, KeepTalkingContextAttachmentDTO)? in
            guard
                let dto = KeepTalkingContextAttachmentDTO(attachment),
                let parentMessageID = dto.parentMessageID
            else { return nil }
            return (parentMessageID, dto)
        }
        self.attachmentsByMessageID = Dictionary(
            grouping: messageAttachments,
            by: \.0
        ).mapValues {
            $0.sorted { lhs, rhs in
                if lhs.1.sortIndex != rhs.1.sortIndex {
                    return lhs.1.sortIndex < rhs.1.sortIndex
                }
                return lhs.1.id.uuidString < rhs.1.id.uuidString
            }.map(\.1)
        }
    }

    public func items(
        after cursors: [KeepTalkingContextSyncTailCursor],
        before: KeepTalkingContextSyncPageKey?
    ) -> (
        items: [KeepTalkingContextMessage],
        nextBefore: KeepTalkingContextSyncPageKey?
    ) {
        let items = cursors.flatMap { cursor -> [KeepTalkingContextMessage] in
            let senderItems = messagesBySender[cursor.sender, default: []]
            let start = min(cursor.startIndex, senderItems.count)
            let end = min(cursor.endIndex, senderItems.count)
            guard start < end else { return [] }
            return Array(senderItems[start..<end])
        }.sortedForSync()
        return KeepTalkingContextSyncPage.newestFirst(
            items,
            before: before,
            key: messagePageKey,
            limit: summary.chunkSize
        )
    }

    public func items(
        in chunks: [KeepTalkingContextSyncChunkCursor],
        before: KeepTalkingContextSyncPageKey?
    ) -> (
        items: [KeepTalkingContextMessage],
        nextBefore: KeepTalkingContextSyncPageKey?
    ) {
        let chunkSize = summary.chunkSize
        let items = chunks.flatMap { cursor -> [KeepTalkingContextMessage] in
            let senderItems = messagesBySender[cursor.sender, default: []]
            let (rawStart, overflow) = cursor.index.multipliedReportingOverflow(
                by: chunkSize
            )
            guard !overflow else { return [] }
            let start = min(rawStart, senderItems.count)
            let end = min(cursor.endIndex, senderItems.count)
            guard start < end else { return [] }
            return Array(senderItems[start..<end])
        }.sortedForSync()
        return KeepTalkingContextSyncPage.newestFirst(
            items,
            before: before,
            key: messagePageKey,
            limit: chunkSize
        )
    }

    public func attachments(
        for messages: [KeepTalkingContextMessage]
    ) -> [KeepTalkingContextAttachmentDTO] {
        var attachments: [KeepTalkingContextAttachmentDTO] = []
        for message in messages {
            guard let messageID = message.id else {
                continue
            }
            attachments.append(
                contentsOf: attachmentsByMessageID[messageID, default: []]
            )
        }
        return attachments
    }
}

/// A persisted message's canonical `(timestamp, id)` position — shared by sync
/// paging, the turning-point derivation and tombstone placement.
func messagePageKey(
    _ message: KeepTalkingContextMessage
) -> KeepTalkingContextSyncPageKey {
    KeepTalkingContextSyncPageKey(
        timestamp: message.timestamp,
        id: requireMessageID(message)
    )
}

extension KeepTalkingSyncActuator {
    @KeepTalkingOperation
    private static func contextSyncSummary(
        _ kt: any KeepTalkingReceivingContext,
        for context: UUID
    ) async throws -> KeepTalkingContextSyncMetadata {
        try await kt.syncSummaries.summary(
            of: context, chunkSize: kt.config.contextSyncChunkSize, on: kt.database
        ) {
            try await contextSyncSnapshot(kt, for: context).summary
        }
    }

    /// Built on the background `KeepTalkingContextScanQueue`, never on the
    /// caller's task.
    @KeepTalkingOperation
    private static func contextSyncSnapshot(
        _ kt: any KeepTalkingReceivingContext,
        for context: UUID
    ) async throws -> KeepTalkingContextSyncSnapshot {
        try await KeepTalkingContextScanQueue.shared.run(for: kt.syncSummaries, context: context) {
            try await buildContextSyncSnapshot(kt, for: context)
        }
    }

    private static func buildContextSyncSnapshot(
        _ kt: any KeepTalkingReceivingContext,
        for context: UUID
    ) async throws -> KeepTalkingContextSyncSnapshot {
        let database = kt.database
        _ = try await KeepTalkingContextActuator.requireContext(context)(database)
        let chunkSize = kt.config.contextSyncChunkSize
        let messages = try await KeepTalkingContextScanQueue.readPaged(id: \.id) {
            after, limit in
            let query = KeepTalkingContextMessage.query(on: database)
                .filter(\.$context.$id, .equal, context)
            if let after {
                query.filter(\.$id, .greaterThan, after)
            }

            return try await query.sort(\.$id, .ascending).range(..<limit).all()
        }
        let attachments = try await KeepTalkingContextScanQueue.readPaged(id: \.id) {
            after, limit in
            let query = KeepTalkingContextAttachment.query(on: database)
                .filter(\.$context.$id, .equal, context)
            if let after {
                query.filter(\.$id, .greaterThan, after)
            }

            return try await query.sort(\.$id, .ascending).range(..<limit).all()
        }

        let deleted = try await KeepTalkingMessagingActuator.deletedMessageIDs(
            in: context
        )(kt)

        return KeepTalkingContextSyncSnapshot(
            context: context,
            messages: messages.filter { message in
                message.id.map { !deleted.contains($0) } ?? true
            },
            attachments: attachments,
            chunkSize: chunkSize
        )
    }
}
