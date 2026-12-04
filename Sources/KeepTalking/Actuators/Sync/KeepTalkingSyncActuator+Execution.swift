import FluentKit
import Foundation

extension KeepTalkingSyncActuator {
    @KeepTalkingOperation
    private static func executeContextSyncSummaryRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncSummaryRequest
    ) async throws -> KeepTalkingContextSyncSummaryResult {
        // The requester's alias rides its request; ours rides the result.
        if let alias = request.alias {
            try? await KeepTalkingNodesActuator.receiveScopedAlias(
                alias,
                from: request.requester
            )(kt)
        }
        let snapshot = try await contextSyncSnapshot(for: request.context)(kt)
        var sideNotes:
            (
                items: [KeepTalkingSideNoteDTO], nextBefore: KeepTalkingSideNotePageKey?
            )?
        if request.sideNoteDigest
            != (try await KeepTalkingMessagingActuator.sideNoteDigest(in: request.context)(kt))
        {
            sideNotes = try await sideNotesPage(kt, in: request.context, before: nil)
        }
        let deletionDigest = try await KeepTalkingMessagingActuator.messageDeletionDigest(
            in: request.context
        )(kt)
        var messageDeletions:
            (
                items: [KeepTalkingMessageTombstone], nextBefore: KeepTalkingContextSyncPageKey?
            )?
        if request.messageDeletionDigest != deletionDigest {
            messageDeletions = try await messageDeletionsPage(
                kt,
                in: request.context,
                before: nil
            )
        }

        return KeepTalkingContextSyncSummaryResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            summary: snapshot.summary,
            sideNotes: sideNotes?.items,
            sideNotesNextBefore: sideNotes?.nextBefore,
            messageDeletions: messageDeletions?.items,
            messageDeletionsNextBefore: messageDeletions?.nextBefore,
            messageDeletionDigest: deletionDigest,
            alias: try? await KeepTalkingNodesActuator.ownScopedAlias()(kt)
        )
    }

    // MARK: - Whole-set pages

    private static func sideNotesPage(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        before: KeepTalkingSideNotePageKey?
    ) async throws -> (
        items: [KeepTalkingSideNoteDTO], nextBefore: KeepTalkingSideNotePageKey?
    ) {
        KeepTalkingContextSyncPage.newestFirst(
            KeepTalkingSideNoteDigest.canonicallyOrdered(
                try await KeepTalkingMessagingActuator.allSideNoteDTOs(in: contextID)(kt.context)
            ),
            before: before,
            key: KeepTalkingSideNotePageKey.init
        )
    }

    private static func messageDeletionsPage(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        before: KeepTalkingContextSyncPageKey?
    ) async throws -> (
        items: [KeepTalkingMessageTombstone], nextBefore: KeepTalkingContextSyncPageKey?
    ) {
        KeepTalkingContextSyncPage.newestFirst(
            try await KeepTalkingMessagingActuator.messageTombstones(in: contextID)(kt.localStore.database)
                .sorted { $0.pageKey < $1.pageKey },
            before: before,
            key: \.pageKey
        )
    }

    @KeepTalkingOperation
    private static func executeSideNotesPageRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncSideNotesPageRequest
    ) async throws -> KeepTalkingContextSyncSideNotesPageResult {
        let page = try await sideNotesPage(
            kt,
            in: request.context,
            before: request.before
        )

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
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncMessageDeletionsPageRequest
    ) async throws -> KeepTalkingContextSyncMessageDeletionsPageResult {
        let page = try await messageDeletionsPage(
            kt,
            in: request.context,
            before: request.before
        )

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
        _ kt: KeepTalkingClientContext,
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
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncSideNotesPageRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncSideNotesPageResult {
        try await dispatchSetPageRequest(
            kt,
            request,
            registry: kt.syncSideNotePages,
            generation: generation,
            execute: { try await executeSideNotesPageRequest($0)(kt) },
            wrap: { .sideNotesPageRequest($0) }
        )
    }

    @KeepTalkingOperation
    private static func dispatchMessageDeletionsPageRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncMessageDeletionsPageRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncMessageDeletionsPageResult {
        try await dispatchSetPageRequest(
            kt,
            request,
            registry: kt.syncMessageDeletionPages,
            generation: generation,
            execute: { try await executeMessageDeletionsPageRequest($0)(kt) },
            wrap: { .messageDeletionsPageRequest($0) }
        )
    }

    private static func dispatchSetPageRequest<Cursor, Result: Sendable>(
        _ kt: KeepTalkingClientContext,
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
        _ kt: KeepTalkingClientContext,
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
            let remote = try await collectSyncSetPages(
                firstPage: firstPage,
                nextBefore: result.messageDeletionsNextBefore,
                request: { setPageRequest(kt, for: result, before: $0) },
                dispatch: pages.messageDeletions
            )
            try await KeepTalkingMessagingActuator.mergeMessageDeletions(
                remote,
                contextID: result.context
            )(kt)

            // The responder sent its whole set, so whatever we hold beyond it is
            // exactly what it lacks. Push that now, so it stops serving those
            // rows back to us this round rather than one heartbeat later.
            if let responderDigest = result.messageDeletionDigest,
                responderDigest
                    != (try await KeepTalkingMessagingActuator.messageDeletionDigest(
                        in: result.context
                    )(kt))
            {
                let remoteIDs = Set(remote.map(\.messageID))
                let missing = try await KeepTalkingMessagingActuator.messageTombstones(
                    in: result.context
                )(kt.database).filter { !remoteIDs.contains($0.messageID) }
                KeepTalkingMessagingActuator.publishMessageDeletions(
                    missing,
                    in: result.context
                )(kt)
            }
        }

        if let firstPage = result.sideNotes {
            let notes = try await collectSyncSetPages(
                firstPage: firstPage,
                nextBefore: result.sideNotesNextBefore,
                request: { setPageRequest(kt, for: result, before: $0) },
                dispatch: pages.sideNotes
            )
            if try await KeepTalkingMessagingActuator.mergeSideNotes(
                notes,
                contextID: result.context
            )(kt) {
                await KeepTalkingMessagingActuator.notifySideNotesChanged(result.context)(kt)
            }
        }
    }

    static func executeContextSyncTailRequest(
        _ kt: KeepTalkingClientContext,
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
        _ kt: KeepTalkingClientContext,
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
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncAttachmentRecordsRequest
    ) async throws -> KeepTalkingContextSyncAttachmentRecordsResult {
        let attachmentDTOs: [KeepTalkingContextAttachmentDTO]
        if request.messageIDs.isEmpty {
            attachmentDTOs = []
        } else {
            let rows = try await KeepTalkingContextAttachment.query(
                on: kt.localStore.database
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
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingContextSyncAttachmentRecordsResult
    ) async throws {
        guard !result.attachments.isEmpty else { return }
        let savedAttachments = try await KeepTalkingMessagingActuator.saveIncomingAttachments(
            result.attachments
        )(kt.context)
        if !savedAttachments.isEmpty {
            try await KeepTalkingTransferActuator.requestAttachmentBlobsIfNeeded(
                for: savedAttachments,
                in: result.context
            )(kt)
        }
    }

    static func persistContextSyncMessagesResult(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingContextSyncMessagesResult
    ) async throws {
        try await KeepTalkingMessagingActuator.saveIncomingMessages(
            result.messages,
            in: result.context
        )(kt.context)
        let savedAttachments = try await KeepTalkingMessagingActuator.saveIncomingAttachments(
            result.attachments
        )(kt.context)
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

    static func remote(_ kt: KeepTalkingClientContext, generation: UInt64?) -> Self {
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
