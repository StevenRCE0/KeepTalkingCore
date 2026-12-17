import Foundation

/// Upkeep of a followed conversation. Nothing waits for it, and any part of it
/// may fail: the next round makes up for it.
extension KeepTalkingNodesActuator {
    /// What opening a conversation sets off, after its client took over.
    @KeepTalkingOperation
    private static func settleIn(_ kt: KeepTalkingClient) async {
        await withKeepTalkingClient(kt, lane: .background) { kt in
            try? await kt.threadSyncedMessages()
            await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(kt)
            await bringUpToDate(with: kt.onlineNodeIDs().subtracting([kt.config.node]))(kt)
            await registerNodeIDOnce(kt)
        }
    }

    /// For an open conversation, when it opens and when members come online.
    @KeepTalkingOperation
    private static func bringUpToDate(_ kt: KeepTalkingClient, with nodes: Set<UUID>) async {
        await withKeepTalkingClient(kt, lane: .background) { kt in
            if !nodes.isEmpty {
                reassertActiveVoiceCall()(kt)
                for node in nodes { await sync(kt, opened: node, greeting: true) }
            }
            await KeepTalkingMessagingActuator.drainOutbox()(kt)
            if !nodes.isEmpty, !Task.isCancelled { await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt) }
        }
    }

    /// Every 30 seconds in an open conversation; `syncs` less often off screen.
    @KeepTalkingOperation
    private static func heartbeat(_ kt: KeepTalkingClient, syncs: Bool) async {
        await KeepTalkingMessagingActuator.drainOutbox()(kt)
        let nodes = kt.onlineNodeIDs().subtracting([kt.config.node])
        if syncs, !nodes.isEmpty {
            for node in nodes { await sync(kt, opened: node, greeting: false) }
            guard !Task.isCancelled else { return }
            await KeepTalkingWorkspaceActuator.reconcileWorkspaceStages()(kt)
        }
        await KeepTalkingVoiceActuator.sweepStaleVoiceCalls()(kt)
    }

    @KeepTalkingOperation
    private static func greet(_ kt: any KeepTalkingReceivingContext, _ node: UUID) async {
        do {
            try await markNodeDiscovered(node)(kt)
        } catch {
            kt.debug("mark node discovered failed: \(error.localizedDescription)")
        }
        await broadcastLocalNodeState(reason: "online \(node.uuidString.prefix(8))", to: [node])(kt)
    }

    /// When `node`'s turn comes: one conversation at a time per device, the one
    /// on screen first.
    @KeepTalkingOperation
    private static func sync(
        _ kt: any KeepTalkingReceivingContext,
        with node: UUID,
        greeting: Bool = false
    ) async {
        guard let generation = kt.sync.openGeneration else { return }
        await kt.catchUps.run(with: node, for: kt.contextID) {
            guard !Task.isCancelled, kt.onlineNodeIDs().contains(node) else { return }
            if greeting { await greet(node)(kt) }
            await KeepTalkingSyncActuator.syncCurrentContext(with: node, generation: generation)(kt)
            await requestMissingAttachmentRecords(from: node)(kt)
        }
    }

    private static func sync(_ kt: KeepTalkingClient, opened node: UUID, greeting: Bool) async {
        await sync(with: node, greeting: greeting)(kt)
        guard !Task.isCancelled, kt.onlineNodeIDs().contains(node) else { return }
        await syncOngoingTranscripts(kt, with: node)
        kt.trackBackgroundTask(priority: .background) { [weak client = kt] in
            guard let client else { return }
            await recoverAttachmentFiles(client)
        }
    }

    private static func registerNodeIDOnce(_ kt: KeepTalkingClient) async {
        guard kt.kvService != nil, !Task.isCancelled, kt.claimNodeIDRegistration() else { return }
        do {
            try await registerCurrentNodeID()(kt)
        } catch {
            kt.releaseNodeIDRegistration()
            kt.debug("[kv] KV registration failed: \(error)")
        }
    }

    @KeepTalkingOperation
    private static func reassertActiveVoiceCall(_ kt: KeepTalkingClient) {
        guard let activeVoiceSession = kt.activeVoiceSession else { return }
        let payload = KeepTalkingVoiceCallStartedPayload(
            from: kt.config.node,
            contextID: kt.config.contextID,
            sessionID: activeVoiceSession.sessionID
        )
        do {
            try KeepTalkingTransferActuator.sendEnvelope(payload)(kt)
        } catch {
            kt.onLog?("failed to send voice call started: \(error)")
        }
    }

    private static func syncOngoingTranscripts(_ kt: KeepTalkingClient, with node: UUID) async {
        guard let generation = kt.sync.openGeneration else { return }
        for session in KeepTalkingVoiceActuator.ongoingVoiceSessionIDs(in: kt.contextID)(kt) {
            guard !Task.isCancelled else { return }
            await KeepTalkingSyncActuator.syncTranscriptLines(
                session: session,
                contextID: kt.contextID,
                with: node,
                generation: generation
            )(kt)
        }
    }

    private static func recoverAttachmentFiles(_ kt: KeepTalkingClient) async {
        if let avatars = try? await missingSuggestionAvatarBlobIDs()(kt), !Task.isCancelled {
            await KeepTalkingTransferActuator.requestBlobsIfMissing(avatars, in: kt.contextID)(kt)
        }
        guard !Task.isCancelled, kt.config.recentAttachmentSyncLookback > 0 else { return }
        do {
            try await KeepTalkingTransferActuator.requestRecentMissingAttachmentBlobs(
                in: kt.contextID,
                since: Date(timeIntervalSinceNow: -kt.config.recentAttachmentSyncLookback)
            )(kt)
        } catch {
            kt.debug("attachment recovery failed \(error.localizedDescription)")
        }
    }

    @KeepTalkingOperation
    private static func requestMissingAttachmentRecords(
        _ kt: any KeepTalkingReceivingContext,
        from node: UUID
    ) async {
        guard kt.config.recentAttachmentSyncLookback > 0 else { return }
        do {
            try await KeepTalkingTransferActuator.requestRecentMissingAttachmentRecords(
                in: kt.config.contextID,
                since: Date(timeIntervalSinceNow: -kt.config.recentAttachmentSyncLookback),
                from: node
            )(kt)
        } catch {
            kt.debug("attachment records failed peer=\(node.uuidString.lowercased()) \(error.localizedDescription)")
        }
    }
}
