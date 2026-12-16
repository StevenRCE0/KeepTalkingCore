import FluentKit
import Foundation

extension KeepTalkingSyncActuator {
    @KeepTalkingOperation
    private static func executeContextSyncSummaryRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncSummaryRequest
    ) async throws -> KeepTalkingContextSyncSummaryResult {
        // The requester's alias rides its request; ours rides the result.
        if let alias = request.alias {
            try? await KeepTalkingNodesActuator.receiveScopedAlias(
                alias,
                from: request.requester
            )(kt)
        }
        let summary = try await contextSyncSummary(for: request.context)(kt)
        let sideNotes = try await KeepTalkingMessagingActuator.sideNoteSet(kt, in: request.context)
            .firstPage(unlessMatching: request.sideNoteDigest)
        let messageDeletions =
            try await KeepTalkingMessagingActuator
            .messageDeletionSet(kt, in: request.context)
            .firstPage(unlessMatching: request.messageDeletionDigest)

        return KeepTalkingContextSyncSummaryResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            summary: summary,
            sideNotes: sideNotes?.items,
            sideNotesNextBefore: sideNotes?.nextBefore,
            messageDeletions: messageDeletions?.items,
            messageDeletionsNextBefore: messageDeletions?.nextBefore,
            alias: try? await KeepTalkingNodesActuator.ownScopedAlias()(kt)
        )
    }

    // MARK: - Whole-set pages

    @KeepTalkingOperation
    private static func executeSideNotesPageRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncSideNotesPageRequest
    ) async throws -> KeepTalkingContextSyncSideNotesPageResult {
        let page = try await KeepTalkingMessagingActuator.sideNoteSet(kt, in: request.context)
            .page(before: request.before)

        return .init(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            items: page.items,
            nextBefore: page.nextBefore
        )
    }

    @KeepTalkingOperation
    private static func executeMessageDeletionsPageRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncMessageDeletionsPageRequest
    ) async throws -> KeepTalkingContextSyncMessageDeletionsPageResult {
        let page = try await KeepTalkingMessagingActuator.messageDeletionSet(kt, in: request.context)
            .page(before: request.before)

        return .init(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            items: page.items,
            nextBefore: page.nextBefore
        )
    }

    private static func setPageRequest<Cursor: Codable & Sendable & Comparable>(
        _ kt: any KeepTalkingReceivingContext,
        for result: KeepTalkingContextSyncSummaryResult,
        before: Cursor
    ) -> KeepTalkingContextSyncSetPageRequest<Cursor> {
        KeepTalkingContextSyncSetPageRequest(
            context: result.context,
            requester: kt.config.node,
            recipient: result.responder,
            before: before
        )
    }

    @KeepTalkingOperation
    private static func dispatchSideNotesPageRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncSideNotesPageRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncSideNotesPageResult {
        try await dispatchSetPageRequest(
            kt,
            request,
            registry: kt.sync.sideNotePages,
            generation: generation,
            execute: { try await executeSideNotesPageRequest($0)(kt) },
            wrap: { .sideNotesPageRequest($0) }
        )
    }

    @KeepTalkingOperation
    private static func dispatchMessageDeletionsPageRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncMessageDeletionsPageRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncMessageDeletionsPageResult {
        try await dispatchSetPageRequest(
            kt,
            request,
            registry: kt.sync.messageDeletionPages,
            generation: generation,
            execute: { try await executeMessageDeletionsPageRequest($0)(kt) },
            wrap: { .messageDeletionsPageRequest($0) }
        )
    }

    private static func dispatchSetPageRequest<Cursor, Result: Sendable>(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncSetPageRequest<Cursor>,
        registry: KeepTalkingSyncResponseRegistry<Result>,
        generation: UInt64?,
        execute: (KeepTalkingContextSyncSetPageRequest<Cursor>) async throws -> Result,
        wrap:
            @escaping @Sendable (KeepTalkingContextSyncSetPageRequest<Cursor>) ->
            KeepTalkingContextSyncEnvelope
    ) async throws -> Result {
        if request.recipient == kt.config.node {
            return try await execute(request)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }
        return try await registry.response(
            for: request.request,
            timeout: contextSyncResultTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(wrap(request))(kt)
            }
        )
    }

    /// Requester side: reassemble every whole set a summary result carried.
    ///
    /// Tombstones and side notes are merged here, each once and whole; the
    /// responder's alias is kept too.
    @KeepTalkingOperation
    private static func absorbSummarySets(
        _ kt: any KeepTalkingReceivingContext,
        _ result: KeepTalkingContextSyncSummaryResult,
        pages: KeepTalkingContextSyncSetPages
    ) async throws {
        if let alias = result.alias {
            try? await KeepTalkingNodesActuator.receiveScopedAlias(
                alias,
                from: result.responder
            )(kt)
        }
        if let firstPage = result.messageDeletions {
            try await KeepTalkingMessagingActuator.messageDeletionSet(kt, in: result.context).absorb(
                firstPage: firstPage,
                nextBefore: result.messageDeletionsNextBefore,
                request: { setPageRequest(kt, for: result, before: $0) },
                dispatch: pages.messageDeletions
            )
        }
        if let firstPage = result.sideNotes {
            try await KeepTalkingMessagingActuator.sideNoteSet(kt, in: result.context).absorb(
                firstPage: firstPage,
                nextBefore: result.sideNotesNextBefore,
                request: { setPageRequest(kt, for: result, before: $0) },
                dispatch: pages.sideNotes
            )
        }
    }

    static func executeContextSyncTailRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncTailRequest
    ) async throws -> KeepTalkingContextSyncMessagesResult {
        let snapshot = try await contextSyncSnapshot(for: request.context)(kt)
        let page = snapshot.items(
            after: request.senders,
            before: request.before
        )

        return KeepTalkingContextSyncMessagesResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            messages: page.items,
            attachments: snapshot.attachments(for: page.items),
            nextBefore: page.nextBefore
        )
    }

    static func executeContextSyncChunkRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncChunkRequest
    ) async throws -> KeepTalkingContextSyncMessagesResult {
        let snapshot = try await contextSyncSnapshot(for: request.context)(kt)
        let page = snapshot.items(
            in: request.chunks,
            before: request.before
        )

        return KeepTalkingContextSyncMessagesResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            messages: page.items,
            attachments: snapshot.attachments(for: page.items),
            nextBefore: page.nextBefore
        )
    }

    /// Responder side: return every attachment DTO we hold for the requested
    /// message IDs. The requester filters out ones it already has, so it's
    /// safe to return all of them.
    static func executeContextSyncAttachmentRecordsRequest(
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncAttachmentRecordsRequest
    ) async throws -> KeepTalkingContextSyncAttachmentRecordsResult {
        let attachmentDTOs: [KeepTalkingContextAttachmentDTO]
        if request.messageIDs.isEmpty {
            attachmentDTOs = []
        } else {
            let rows = try await KeepTalkingContextAttachment.query(
                on: kt.database
            )
            .filter(\.$context.$id, .equal, request.context)
            .filter(\.$parentMessage.$id ~~ request.messageIDs)
            .all()
            attachmentDTOs = rows.compactMap(KeepTalkingContextAttachmentDTO.init)
        }

        return KeepTalkingContextSyncAttachmentRecordsResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            attachments: attachmentDTOs
        )
    }

    /// Requester side: persist recovered attachment records. `saveIncomingAttachments`
    /// dedups against what we already have and pulls blobs for the newly-linked
    /// ones, so this both creates missing records and kicks off their downloads.
    static func persistContextSyncAttachmentRecordsResult(
        _ kt: any KeepTalkingReceivingContext,
        _ result: KeepTalkingContextSyncAttachmentRecordsResult
    ) async throws {
        guard !result.attachments.isEmpty else { return }
        let savedAttachments = try await KeepTalkingMessagingActuator.saveIncomingAttachments(
            result.attachments
        )(kt)
        if !savedAttachments.isEmpty {
            try await KeepTalkingTransferActuator.requestAttachmentBlobsIfNeeded(
                for: savedAttachments,
                in: result.context
            )(kt)
        }
    }

    static func persistContextSyncMessagesResult(
        _ kt: any KeepTalkingReceivingContext,
        _ result: KeepTalkingContextSyncMessagesResult
    ) async throws {
        try await KeepTalkingMessagingActuator.saveIncomingMessages(
            result.messages,
            in: result.context
        )(kt)
        let savedAttachments = try await KeepTalkingMessagingActuator.saveIncomingAttachments(
            result.attachments
        )(kt)
        if !savedAttachments.isEmpty {
            try await KeepTalkingTransferActuator.requestAttachmentBlobsIfNeeded(
                for: savedAttachments,
                in: result.context
            )(kt)
        }
        // Marks are deliberately NOT consumed here. Pages arrive newest-first,
        // so mid-sync the local message list is a suffix of the context and the
        // spans between turning points would be wrong. The driver consumes once,
        // on completion.
    }
}

/// Where a requester fetches the pages after a whole set's first one.
///
/// `remote` goes over the transport to the summary's responder; tests point
/// these straight at another client's page executors instead.
struct KeepTalkingContextSyncSetPages: Sendable {
    let sideNotes:
        @Sendable (KeepTalkingContextSyncSideNotesPageRequest) async throws ->
            KeepTalkingContextSyncSideNotesPageResult
    let messageDeletions:
        @Sendable (KeepTalkingContextSyncMessageDeletionsPageRequest) async throws ->
            KeepTalkingContextSyncMessageDeletionsPageResult

    static func remote(_ kt: any KeepTalkingReceivingContext, generation: UInt64?) -> Self {
        Self(
            sideNotes: {
                try await KeepTalkingSyncActuator.dispatchSideNotesPageRequest(
                    $0,
                    generation: generation
                )(kt)
            },
            messageDeletions: {
                try await KeepTalkingSyncActuator.dispatchMessageDeletionsPageRequest(
                    $0,
                    generation: generation
                )(kt)
            }
        )
    }
}
