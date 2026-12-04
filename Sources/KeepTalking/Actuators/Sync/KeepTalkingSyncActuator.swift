import FluentKit
import Foundation

/// Context and transcript synchronization domain.
public enum KeepTalkingSyncActuator {
    static let contextSyncResultTimeoutSeconds: TimeInterval = 15

    @KeepTalkingOperation
    private static func syncCurrentContext(
        _ kt: KeepTalkingClientContext,
        with node: UUID,
        generation: UInt64
    ) async {
        guard
            node != kt.config.node,
            kt.client.isConnectionLifecycleActive(generation)
        else { return }
        await kt.contextSyncSingleFlight.run(
            for: node,
            generation: generation
        ) { [weak client = kt.client] in
            guard
                let client,
                client.isConnectionLifecycleActive(generation)
            else { return }
            // Nothing on screen waits on a sync: its reads and page writes
            // yield to the user's own.
            await withKeepTalkingClient(client.context, lane: .background) { kt in
                await performContextSync(
                    kt,
                    with: node,
                    generation: generation
                )
            }
        }
    }

    private static func performContextSync(
        _ kt: KeepTalkingClientContext,
        with node: UUID,
        generation: UInt64
    ) async {
        let syncID = UUID()
        let contextID = kt.config.contextID
        await kt.client.notifyContextSync(
            KeepTalkingContextSyncEvent(
                syncID: syncID,
                contextID: contextID,
                peerID: node,
                phase: .started
            )
        )
        do {
            let context = try await KeepTalkingContextActuator.requireContext(contextID)(kt.database)
            let persistedContextID = try context.requireID()

            // Messages: the shared summary→tail→chunk reconcile (see runSyncReconcile).
            try await runSyncReconcile(
                KeepTalkingSyncReconcile(
                    localSummary: {
                        try await contextSyncSnapshot(for: persistedContextID)(kt).summary
                    },
                    remoteSummary: {
                        let result = try await dispatchContextSyncSummaryRequest(
                            to: node,
                            in: context,
                            generation: generation
                        )(kt)
                        // Tombstones first: they delete rows, and the cursors
                        // below are computed from what is left.
                        try await absorbSummarySets(
                            result,
                            pages: .remote(kt, generation: generation)
                        )(kt)
                        return result.summary
                    },
                    makeTail: { local, remote in
                        KeepTalkingContextSyncTailRequest(
                            context: persistedContextID,
                            requester: kt.config.node,
                            recipient: node,
                            local: local,
                            remote: remote
                        )
                    },
                    dispatchTail: {
                        try await dispatchContextSyncTailRequest(
                            $0,
                            generation: generation
                        )(kt)
                    },
                    makeChunk: { local, remote in
                        KeepTalkingContextSyncChunkRequest(
                            context: persistedContextID,
                            requester: kt.config.node,
                            recipient: node,
                            local: local,
                            remote: remote
                        )
                    },
                    dispatchChunk: {
                        try await dispatchContextSyncChunkRequest(
                            $0,
                            generation: generation
                        )(kt)
                    },
                    persist: { result in
                        try await persistContextSyncMessagesResult(kt, result)
                        let messageIDs = result.messages.compactMap(\.id)
                        guard !messageIDs.isEmpty else { return }
                        await kt.client.notifyContextSync(
                            KeepTalkingContextSyncEvent(
                                syncID: syncID,
                                contextID: persistedContextID,
                                peerID: node,
                                phase: .messagesApplied(messageIDs)
                            )
                        )
                    }
                )
            )

            // Attachment recovery is no longer nested here — it's a first-class
            // ContextMaintenance task (`recoverAttachments`).

            guard kt.client.isConnectionLifecycleActive(generation) else {
                throw KeepTalkingClientError.clientDisconnected
            }

            try await threadAfterSync(in: persistedContextID)(kt)

            kt.client.debug(
                "context sync complete peer=\(node.uuidString.lowercased()) context=\(persistedContextID.uuidString.lowercased())"
            )
            await kt.client.notifyContextSync(
                KeepTalkingContextSyncEvent(
                    syncID: syncID,
                    contextID: persistedContextID,
                    peerID: node,
                    phase: .completed
                )
            )
        } catch {
            kt.client.debug(
                "context sync failed peer=\(node.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
            await kt.client.notifyContextSync(
                KeepTalkingContextSyncEvent(
                    syncID: syncID,
                    contextID: contextID,
                    peerID: node,
                    phase: .failed(error.localizedDescription)
                )
            )
        }
    }

    /// What a completed sync does to threading.
    ///
    /// Every page has landed, so this node now holds every turning point the
    /// peer holds and every message those name, plus any it marked itself
    /// that the peer hasn't pulled yet. Re-threading from that is at least as
    /// informed as the peer's own threading; taking the peer's word instead
    /// reopened the thread a newer local mark had closed.
    @KeepTalkingOperation
    private static func threadAfterSync(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws {
        try await KeepTalkingMessagingActuator.applyLocalTurningPointMarkThreading(
            in: contextID
        )(kt)
        try await KeepTalkingMessagingActuator.consumePendingMarks(in: contextID)(kt)
    }

    @KeepTalkingOperation
    private static func handleIncomingContextSyncEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingContextSyncEnvelope
    ) async throws {
        switch envelope {
            // Side-note push: broadcast, so ignore our own echo.
            case .sideNotesPush(let push):
                guard push.origin != kt.config.node else { return }
                if try await KeepTalkingMessagingActuator.mergeSideNotes(
                    push.sideNotes,
                    contextID: push.context
                )(kt) {
                    await KeepTalkingMessagingActuator.notifySideNotesChanged(push.context)(kt)
                }
            // Tombstone push: broadcast, so ignore our own echo.
            case .messageDeletionsPush(let push):
                guard push.origin != kt.config.node else { return }
                try await KeepTalkingMessagingActuator.mergeMessageDeletions(
                    push.tombstones,
                    contextID: push.context
                )(kt)
            // Alias push: what a member calls itself here. Broadcast too.
            case .aliasPush(let push):
                guard push.origin != kt.config.node else { return }
                try await KeepTalkingNodesActuator.receiveScopedAlias(
                    push.alias,
                    from: push.origin
                )(kt)

            // Requests: respond if addressed to us (execute + send wrapped result).
            case .summaryRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: { try await executeContextSyncSummaryRequest($0)(kt) },
                    wrap: { .summaryResult($0) }
                )
            case .tailRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: { try await executeContextSyncTailRequest(kt, $0) },
                    wrap: { .messagesResult($0) }
                )
            case .chunkRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: { try await executeContextSyncChunkRequest(kt, $0) },
                    wrap: { .messagesResult($0) }
                )
            case .attachmentRecordsRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: {
                        try await executeContextSyncAttachmentRecordsRequest(kt, $0)
                    },
                    wrap: { .attachmentRecordsResult($0) }
                )
            case .transcriptSummaryRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: {
                        try await executeContextSyncTranscriptSummaryRequest($0)(kt)
                    },
                    wrap: { .transcriptSummaryResult($0) }
                )
            case .transcriptTailRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: {
                        try await executeContextSyncTranscriptTailRequest($0)(kt)
                    },
                    wrap: { .transcriptLinesResult($0) }
                )
            case .transcriptChunkRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: {
                        try await executeContextSyncTranscriptChunkRequest($0)(kt)
                    },
                    wrap: { .transcriptLinesResult($0) }
                )
            case .sideNotesPageRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: { try await executeSideNotesPageRequest($0)(kt) },
                    wrap: { .sideNotesPageResult($0) }
                )
            case .messageDeletionsPageRequest(let request):
                try await respond(
                    kt,
                    to: request,
                    execute: {
                        try await executeMessageDeletionsPageRequest($0)(kt)
                    },
                    wrap: { .messageDeletionsPageResult($0) }
                )

            // Results: hand off to the matching registry's waiter.
            case .summaryResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.syncSummaries.resolve(result.request, with: result)
            case .messagesResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.syncMessages.resolve(result.request, with: result)
            case .transcriptSummaryResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.syncTranscriptSummaries.resolve(result.request, with: result)
            case .transcriptLinesResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.syncTranscriptLines.resolve(result.request, with: result)
            case .sideNotesPageResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.syncSideNotePages.resolve(result.request, with: result)
            case .messageDeletionsPageResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.syncMessageDeletionPages.resolve(result.request, with: result)
            case .failureResult(let result):
                guard result.requester == kt.config.node else { return }
                let error = KeepTalkingClientError.contextSyncRemoteFailure(
                    requestID: result.request,
                    responder: result.responder,
                    message: result.message
                )
                let handled = [
                    kt.syncSummaries.fail(result.request, error: error),
                    kt.syncMessages.fail(result.request, error: error),
                    kt.syncTranscriptSummaries.fail(result.request, error: error),
                    kt.syncTranscriptLines.fail(result.request, error: error),
                    kt.syncSideNotePages.fail(result.request, error: error),
                    kt.syncMessageDeletionPages.fail(result.request, error: error),
                ].contains(true)
                guard !handled else { return }
                kt.client.debug(
                    "unmatched context sync failure request=\(result.request.uuidString.lowercased()) peer=\(result.responder.uuidString.lowercased()) error=\(result.message)"
                )

            // Attachment records results don't follow the request→result-waiter
            // shape: they persist on arrival.
            case .attachmentRecordsResult(let result):
                guard result.requester == kt.config.node else { return }
                try await persistContextSyncAttachmentRecordsResult(kt, result)
        }
    }

    /// Responder boilerplate shared by every request arm: ignore requests not
    /// addressed to us, otherwise execute and send back the wrapped result.
    private static func respond<Request: KeepTalkingContextSyncDirectedRequest, Result>(
        _ kt: KeepTalkingClientContext,
        to request: Request,
        execute: (Request) async throws -> Result,
        wrap: (Result) -> KeepTalkingContextSyncEnvelope
    ) async throws {
        guard request.recipient == kt.config.node else { return }
        do {
            try KeepTalkingTransferActuator.sendEnvelope(wrap(try await execute(request)))(kt)
        } catch {
            try KeepTalkingTransferActuator.sendEnvelope(
                KeepTalkingContextSyncEnvelope.failureResult(
                    KeepTalkingContextSyncFailureResult(
                        request: request.request,
                        context: request.context,
                        requester: request.requester,
                        responder: kt.config.node,
                        message: error.localizedDescription
                    )
                )
            )(kt)
        }
    }

    @KeepTalkingOperation
    private static func dispatchContextSyncSummaryRequest(
        _ kt: KeepTalkingClientContext,
        to node: UUID,
        in context: KeepTalkingContext,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncSummaryResult {
        let contextID = try context.requireID()
        let request = KeepTalkingContextSyncSummaryRequest(
            context: contextID,
            requester: kt.config.node,
            recipient: node,
            // Computed here rather than by the caller so no dispatch site can
            // forget them and silently disable side-note or deletion sync.
            sideNoteDigest: try await KeepTalkingMessagingActuator.sideNoteDigest(
                in: contextID
            )(kt),
            messageDeletionDigest: try await KeepTalkingMessagingActuator.messageDeletionDigest(
                in: contextID
            )(kt),
            // Best effort: an alias that can't be read never holds up a sync.
            alias: try? await KeepTalkingNodesActuator.ownScopedAlias()(kt)
        )

        if node == kt.config.node {
            return try await executeContextSyncSummaryRequest(request)(kt)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.syncSummaries.response(
            for: request.request,
            timeout: contextSyncResultTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingContextSyncEnvelope.summaryRequest(request)
                )(kt)
            }
        )
    }

    @KeepTalkingOperation
    private static func dispatchContextSyncTailRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncTailRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncMessagesResult {
        if request.recipient == kt.config.node {
            return try await executeContextSyncTailRequest(kt, request)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.syncMessages.response(
            for: request.request,
            timeout: contextSyncResultTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingContextSyncEnvelope.tailRequest(request)
                )(kt)
            }
        )
    }

    @KeepTalkingOperation
    private static func dispatchContextSyncChunkRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncChunkRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncMessagesResult {
        if request.recipient == kt.config.node {
            return try await executeContextSyncChunkRequest(kt, request)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.syncMessages.response(
            for: request.request,
            timeout: contextSyncResultTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingContextSyncEnvelope.chunkRequest(request)
                )(kt)
            }
        )
    }

    @KeepTalkingOperation
    private static func openContextSyncRequests(
        _ kt: KeepTalkingClientContext,
        generation: UInt64
    ) {
        kt.syncSummaries.open(generation: generation)
        kt.syncMessages.open(generation: generation)
        kt.syncTranscriptSummaries.open(generation: generation)
        kt.syncTranscriptLines.open(generation: generation)
        kt.syncSideNotePages.open(generation: generation)
        kt.syncMessageDeletionPages.open(generation: generation)
        kt.contextSyncSingleFlight.open(generation: generation)
    }

    /// Close registration and fail every in-flight request — on disconnect.
    @KeepTalkingOperation
    private static func failAllPendingContextSync(
        _ kt: KeepTalkingClientContext,
        error: Error
    ) {
        kt.contextSyncSingleFlight.cancelAll()
        kt.syncSummaries.close(error: error)
        kt.syncMessages.close(error: error)
        kt.syncTranscriptSummaries.close(error: error)
        kt.syncTranscriptLines.close(error: error)
        kt.syncSideNotePages.close(error: error)
        kt.syncMessageDeletionPages.close(error: error)
    }
}
