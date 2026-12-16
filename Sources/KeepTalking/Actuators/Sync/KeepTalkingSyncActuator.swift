import FluentKit
import Foundation

/// Context and transcript synchronization domain.
public enum KeepTalkingSyncActuator {
    static let contextSyncResultTimeoutSeconds: TimeInterval = 15

    @KeepTalkingOperation
    private static func syncCurrentContext(
        _ kt: any KeepTalkingReceivingContext,
        with node: UUID,
        generation: UInt64
    ) async {
        guard
            node != kt.config.node,
            kt.sync.isOpen(generation)
        else { return }
        await kt.sync.singleFlight.run(
            for: node,
            generation: generation
        ) { [weak client = kt] in
            guard
                let client,
                client.sync.isOpen(generation)
            else { return }
            // Nothing on screen waits on a sync: its reads and page writes
            // yield to the user's own.
            await withKeepTalkingClient(client, lane: .background) { kt in
                await performContextSync(
                    kt,
                    with: node,
                    generation: generation
                )
            }
        }
    }

    /// Syncs with `node` when its turn comes, unless it went offline meanwhile.
    @KeepTalkingOperation
    private static func catchUp(
        _ kt: any KeepTalkingReceivingContext,
        with node: UUID,
        generation: UInt64
    ) async {
        await kt.catchUps.run(with: node, for: kt.contextID) {
            guard !Task.isCancelled, kt.onlineNodeIDs().contains(node) else { return }
            await syncCurrentContext(with: node, generation: generation)(kt)
        }
    }

    private static func performContextSync(
        _ kt: any KeepTalkingReceivingContext,
        with node: UUID,
        generation: UInt64
    ) async {
        let syncID = UUID()
        let contextID = kt.config.contextID
        kt.notifyContextSync(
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
                        try await contextSyncSummary(for: persistedContextID)(kt)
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
                        kt.notifyContextSync(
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

            guard kt.sync.isOpen(generation) else {
                throw KeepTalkingClientError.clientDisconnected
            }

            let synced = try await KeepTalkingContextActuator.requireContext(contextID)(kt.database)
            let changed = synced.syncRevision != context.syncRevision
            if changed { try await kt.threadSyncedMessages() }

            kt.debug(
                "context sync complete peer=\(node.uuidString.lowercased()) context=\(persistedContextID.uuidString.lowercased())"
            )
            kt.notifyContextSync(
                KeepTalkingContextSyncEvent(
                    syncID: syncID,
                    contextID: persistedContextID,
                    peerID: node,
                    phase: .completed(changed: changed)
                )
            )
            kt.sync.succeeded(with: node)
        } catch {
            kt.debug(
                "context sync failed peer=\(node.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
            kt.notifyContextSync(
                KeepTalkingContextSyncEvent(
                    syncID: syncID,
                    contextID: contextID,
                    peerID: node,
                    phase: .failed(error.localizedDescription)
                )
            )
            retrySync(kt, with: node, generation: generation)
        }
    }

    /// A connection that just came back can lose a request, and nothing else
    /// would ask again for minutes.
    private static func retrySync(
        _ kt: any KeepTalkingReceivingContext,
        with node: UUID,
        generation: UInt64
    ) {
        guard kt.sync.isOpen(generation), let delay = kt.sync.retryDelay(after: node) else { return }
        Task { [weak kt] in
            try? await Task.sleep(for: delay)
            guard let kt, kt.sync.isOpen(generation), kt.onlineNodeIDs().contains(node) else { return }
            await catchUp(with: node, generation: generation)(kt)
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
        _ kt: KeepTalkingClient,
        in contextID: UUID
    ) async throws {
        try await KeepTalkingMessagingActuator.applyLocalTurningPointMarkThreading(
            in: contextID
        )(kt)
        try await KeepTalkingMessagingActuator.consumePendingMarks(in: contextID)(kt)
    }

    @KeepTalkingOperation
    private static func handleIncomingContextSyncEnvelope(
        _ kt: any KeepTalkingReceivingContext,
        _ envelope: KeepTalkingContextSyncEnvelope
    ) async throws {
        switch envelope {
            // Side-note push: broadcast, so ignore our own echo.
            case .sideNotesPush(let push):
                guard push.origin != kt.config.node else { return }
                try await KeepTalkingMessagingActuator.sideNoteSet(kt, in: push.context)
                    .merge(push.sideNotes)
            // Tombstone push: broadcast, so ignore our own echo.
            case .messageDeletionsPush(let push):
                guard push.origin != kt.config.node else { return }
                try await KeepTalkingMessagingActuator.messageDeletionSet(kt, in: push.context)
                    .merge(push.tombstones)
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
                kt.sync.summaries.resolve(result.request, with: result)
            case .messagesResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.sync.messages.resolve(result.request, with: result)
            case .transcriptSummaryResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.sync.transcriptSummaries.resolve(result.request, with: result)
            case .transcriptLinesResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.sync.transcriptLines.resolve(result.request, with: result)
            case .sideNotesPageResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.sync.sideNotePages.resolve(result.request, with: result)
            case .messageDeletionsPageResult(let result):
                guard result.requester == kt.config.node else { return }
                kt.sync.messageDeletionPages.resolve(result.request, with: result)
            case .failureResult(let result):
                guard result.requester == kt.config.node else { return }
                let error = KeepTalkingClientError.contextSyncRemoteFailure(
                    requestID: result.request,
                    responder: result.responder,
                    message: result.message
                )
                guard !kt.sync.fail(result.request, error: error) else { return }
                kt.debug(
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
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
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

        return try await kt.sync.summaries.response(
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
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncTailRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncMessagesResult {
        if request.recipient == kt.config.node {
            return try await executeContextSyncTailRequest(kt, request)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.sync.messages.response(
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
        _ kt: any KeepTalkingReceivingContext,
        _ request: KeepTalkingContextSyncChunkRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncMessagesResult {
        if request.recipient == kt.config.node {
            return try await executeContextSyncChunkRequest(kt, request)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.sync.messages.response(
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
}
