import FluentKit
import Foundation

// The `transcriptSyncing` use of the context-sync engine: a per-session mirror of
// the message summary → tail → chunk reconcile, but over the flat transcript-line
// table. Dispatched by ContextMaintenance only while a voice session is ongoing
// (no passive heartbeat). Repairs lines a peer missed live — and, because it's
// the same three-phase reconcile as messages, it's correct even when lines
// arrived out of order or with mid-stream gaps (not just an append-only tail).
extension KeepTalkingSyncActuator {
    private static let transcriptSyncTimeoutSeconds: TimeInterval = 15

    // MARK: - Orchestration

    /// Reconcile one session's transcript with `node`: pull its metadata, then the
    /// tail delta, then any diverging chunk. Best-effort — failures are logged, not
    /// thrown (it runs inside maintenance).
    @KeepTalkingOperation
    private static func syncTranscriptLines(
        _ kt: KeepTalkingClientContext,
        session: UUID,
        contextID: UUID,
        with node: UUID,
        generation: UInt64
    ) async {
        guard
            node != kt.config.node,
            kt.client.isConnectionLifecycleActive(generation)
        else { return }
        let sessionTag = session.uuidString.prefix(8)
        let peerTag = node.uuidString.prefix(8)
        do {
            // Same shared summary→tail→chunk reconcile as messages — just over
            // the transcript-line stream, scoped to this session.
            try await runSyncReconcile(
                KeepTalkingSyncReconcile(
                    localSummary: {
                        try await localTranscriptSyncSnapshot(
                            kt,
                            session: session
                        ).summary
                    },
                    remoteSummary: {
                        let result =
                            try await dispatchContextSyncTranscriptSummaryRequest(
                                to: node,
                                session: session,
                                contextID: contextID,
                                generation: generation
                            )(kt)

                        return result.summary
                    },
                    makeTail: { local, remote in
                        KeepTalkingContextSyncTranscriptTailRequest(
                            context: contextID,
                            requester: kt.config.node,
                            recipient: node,
                            session: session,
                            local: local,
                            remote: remote
                        )
                    },
                    dispatchTail: {
                        try await dispatchContextSyncTranscriptTailRequest(
                            $0,
                            generation: generation
                        )(kt)
                    },
                    makeChunk: { local, remote in
                        KeepTalkingContextSyncTranscriptChunkRequest(
                            context: contextID,
                            requester: kt.config.node,
                            recipient: node,
                            session: session,
                            local: local,
                            remote: remote
                        )
                    },
                    dispatchChunk: {
                        try await dispatchContextSyncTranscriptChunkRequest(
                            $0,
                            generation: generation
                        )(kt)
                    },
                    persist: {
                        try await persistTranscriptLines(kt, $0)
                    }
                )
            )
            guard kt.client.isConnectionLifecycleActive(generation) else { return }
            kt.onLog?("[voice-transcript] sync done session=\(sessionTag) peer=\(peerTag)")
        } catch {
            kt.onLog?(
                "[voice-transcript] sync failed session=\(sessionTag) peer=\(peerTag): \(error.localizedDescription)"
            )
        }
    }

    private static func localTranscriptSyncSnapshot(
        _ kt: KeepTalkingClientContext,
        session: UUID
    ) async throws -> KeepTalkingVoiceTranscriptSyncSnapshot {
        let lines = try await KeepTalkingVoiceActuator.loadVoiceTranscriptLines(
            forSession: session
        )(kt.localStore.database)
        return KeepTalkingVoiceTranscriptSyncSnapshot(session: session, lines: lines)
    }

    /// Persist backfilled lines, dedup by id, recording authors as participants.
    /// Fires `onVoiceTranscriptLine` so the live caption UI folds them in too.
    private static func persistTranscriptLines(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingContextSyncTranscriptLinesResult
    ) async throws {
        guard !result.lines.isEmpty else { return }
        var persisted = 0
        for dto in result.lines {
            KeepTalkingVoiceActuator.ensureVoiceCall(
                sessionID: dto.sessionID,
                contextID: dto.contextID,
                participant: dto.author
            )(kt)
            // Upsert so a revised line backfills in place (mutating sync), instead
            // of being skipped as a duplicate with stale text.
            if let existing = try await KeepTalkingVoiceTranscriptLine.find(
                dto.id,
                on: kt.localStore.database
            ) {
                guard existing.text != dto.text else { continue }
                existing.text = dto.text
                existing.sender = dto.sender
                try await existing.update(on: kt.localStore.database)
            } else {
                try await dto.makeModel().create(on: kt.localStore.database)
            }
            persisted += 1
            kt.signals.voiceTranscriptLines.send(
                KeepTalkingVoiceCallTranscriptLinePayload(
                    from: dto.author,
                    contextID: dto.contextID,
                    sessionID: dto.sessionID,
                    lineID: dto.id,
                    sequence: dto.sequence,
                    text: dto.text,
                    sender: dto.sender,
                    timestampMs: UInt64(dto.timestamp.timeIntervalSince1970 * 1000)
                )
            )
        }
        if persisted > 0 {
            kt.onLog?(
                "[voice-transcript] backfilled \(persisted)/\(result.lines.count) line(s) session=\(result.session.uuidString.prefix(8))"
            )
        }
    }

    // MARK: - Responder side (execute)

    @KeepTalkingOperation
    private static func executeContextSyncTranscriptSummaryRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncTranscriptSummaryRequest
    ) async throws -> KeepTalkingContextSyncTranscriptSummaryResult {
        let snapshot = try await localTranscriptSyncSnapshot(
            kt,
            session: request.session
        )

        return KeepTalkingContextSyncTranscriptSummaryResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            session: request.session,
            summary: snapshot.summary
        )
    }

    @KeepTalkingOperation
    private static func executeContextSyncTranscriptTailRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncTranscriptTailRequest
    ) async throws -> KeepTalkingContextSyncTranscriptLinesResult {
        let snapshot = try await localTranscriptSyncSnapshot(
            kt,
            session: request.session
        )
        let page = snapshot.items(
            after: request.senders,
            before: request.before
        )

        return KeepTalkingContextSyncTranscriptLinesResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            session: request.session,
            lines: page.items.compactMap(KeepTalkingVoiceTranscriptLineDTO.init),
            nextBefore: page.nextBefore
        )
    }

    @KeepTalkingOperation
    private static func executeContextSyncTranscriptChunkRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncTranscriptChunkRequest
    ) async throws -> KeepTalkingContextSyncTranscriptLinesResult {
        let snapshot = try await localTranscriptSyncSnapshot(
            kt,
            session: request.session
        )
        let page = snapshot.items(
            in: request.chunks,
            before: request.before
        )

        return KeepTalkingContextSyncTranscriptLinesResult(
            request: request.request,
            context: request.context,
            requester: request.requester,
            responder: kt.config.node,
            session: request.session,
            lines: page.items.compactMap(KeepTalkingVoiceTranscriptLineDTO.init),
            nextBefore: page.nextBefore
        )
    }

    // MARK: - Requester side (dispatch)

    @KeepTalkingOperation
    private static func dispatchContextSyncTranscriptSummaryRequest(
        _ kt: KeepTalkingClientContext,
        to node: UUID,
        session: UUID,
        contextID: UUID,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncTranscriptSummaryResult {
        let request = KeepTalkingContextSyncTranscriptSummaryRequest(
            context: contextID,
            requester: kt.config.node,
            recipient: node,
            session: session
        )
        if node == kt.config.node {
            return try await executeContextSyncTranscriptSummaryRequest(request)(kt)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.syncTranscriptSummaries.response(
            for: request.request,
            timeout: transcriptSyncTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingContextSyncEnvelope.transcriptSummaryRequest(request)
                )(kt)
            }
        )
    }

    @KeepTalkingOperation
    private static func dispatchContextSyncTranscriptTailRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncTranscriptTailRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncTranscriptLinesResult {
        if request.recipient == kt.config.node {
            return try await executeContextSyncTranscriptTailRequest(request)(kt)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.syncTranscriptLines.response(
            for: request.request,
            timeout: transcriptSyncTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingContextSyncEnvelope.transcriptTailRequest(request)
                )(kt)
            }
        )
    }

    @KeepTalkingOperation
    private static func dispatchContextSyncTranscriptChunkRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingContextSyncTranscriptChunkRequest,
        generation: UInt64? = nil
    ) async throws -> KeepTalkingContextSyncTranscriptLinesResult {
        if request.recipient == kt.config.node {
            return try await executeContextSyncTranscriptChunkRequest(request)(kt)
        }
        guard let generation else {
            throw KeepTalkingClientError.clientDisconnected
        }

        return try await kt.syncTranscriptLines.response(
            for: request.request,
            timeout: transcriptSyncTimeoutSeconds,
            generation: generation,
            send: {
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingContextSyncEnvelope.transcriptChunkRequest(request)
                )(kt)
            }
        )
    }
}
