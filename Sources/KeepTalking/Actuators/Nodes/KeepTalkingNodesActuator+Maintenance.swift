import Foundation

/// What kicked off a maintenance pass. Maintenance maps each trigger to a
/// set of tasks, so passive/triggered upkeep lives in ONE place.
enum ContextMaintenanceTrigger: Sendable {
    /// The client just finished connecting its transport.
    case connected
    /// Members came online, or changed route and may have missed something.
    case nodesOnline(Set<UUID>)
    /// Every 30 seconds; `syncs` less often while off screen.
    case heartbeat(syncs: Bool)
}

extension KeepTalkingNodesActuator {
    private static let maintenanceHeartbeatSeconds: TimeInterval = 30
    /// Heartbeats between syncs of a conversation that isn't on screen.
    private static let offScreenSyncInterval = 10

    private static func maintenanceIsActive(
        _ kt: KeepTalkingClient,
        _ generation: UInt64
    ) -> Bool {
        !Task.isCancelled && kt.isConnectionLifecycleActive(generation)
    }

    // MARK: - Loop lifecycle

    @KeepTalkingOperation
    private static func makeMaintenanceTask(
        _ kt: KeepTalkingClient,
        generation: UInt64
    ) -> Task<Void, Never> {
        Task { [weak client = kt] in
            var beats = 0
            while !Task.isCancelled {
                try? await Task.sleep(
                    for: .seconds(maintenanceHeartbeatSeconds)
                )
                guard
                    !Task.isCancelled,
                    let client,
                    client.isConnectionActive(generation)
                else { break }

                beats += 1
                let isOnScreen = client.identity.catchUps.onScreen == client.contextID
                await dispatchMaintenance(
                    .heartbeat(syncs: isOnScreen || beats % offScreenSyncInterval == 0), generation: generation
                )(client)
            }
        }
    }

    // MARK: - Dispatch

    /// Run the task set for `trigger`.
    @KeepTalkingOperation
    private static func dispatchMaintenance(
        _ kt: KeepTalkingClient,
        _ trigger: ContextMaintenanceTrigger,
        generation: UInt64
    ) async {
        guard maintenanceIsActive(kt, generation) else { return }
        switch trigger {
            case .connected:
                try? await kt.threadSyncedMessages()
                guard maintenanceIsActive(kt, generation) else { return }
                await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(kt)

            case .nodesOnline(let nodes):
                await greet(nodes)(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                reassertActiveVoiceCall()(kt)
                await sync(kt, with: nodes, generation: generation)
                guard maintenanceIsActive(kt, generation) else { return }
                await KeepTalkingMessagingActuator.drainOutbox()(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)

            case .heartbeat(let syncs):
                await KeepTalkingMessagingActuator.drainOutbox()(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                let nodes = kt.onlineNodeIDs().subtracting([kt.config.node])
                if syncs, !nodes.isEmpty {
                    await sync(kt, with: nodes, generation: generation)
                    guard maintenanceIsActive(kt, generation) else { return }
                    await KeepTalkingWorkspaceActuator.reconcileWorkspaceStages()(kt)
                    guard maintenanceIsActive(kt, generation) else { return }
                }
                await KeepTalkingVoiceActuator.sweepStaleVoiceCalls()(kt)
        }
    }

    /// What members who just appeared need from us first: our node's state.
    @KeepTalkingOperation
    private static func greet(_ kt: any KeepTalkingReceivingContext, _ nodes: Set<UUID>) async {
        for node in nodes {
            do {
                try await markNodeDiscovered(node)(kt)
            } catch {
                kt.debug("mark node discovered failed: \(error.localizedDescription)")
            }
        }
        await broadcastLocalNodeState(
            reason: "online " + nodes.map { String($0.uuidString.prefix(8)) }.sorted().joined(separator: ","),
            to: nodes
        )(kt)
    }

    private static func sync(_ kt: KeepTalkingClient, with nodes: Set<UUID>, generation: UInt64) async {
        for node in nodes {
            await KeepTalkingSyncActuator.catchUp(with: node, generation: generation)(kt)
            guard maintenanceIsActive(kt, generation) else { return }
            await syncOngoingTranscripts(kt, with: node, generation: generation)
            guard maintenanceIsActive(kt, generation) else { return }
            recoverAttachmentsInBackground(kt, with: node, generation: generation)
        }
    }

    // MARK: - Task bodies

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

    private static func syncOngoingTranscripts(
        _ kt: KeepTalkingClient,
        with node: UUID,
        generation: UInt64
    ) async {
        let sessions = KeepTalkingVoiceActuator.ongoingVoiceSessionIDs(
            in: kt.config.contextID
        )(kt)
        guard !sessions.isEmpty else { return }
        for session in sessions {
            guard maintenanceIsActive(kt, generation) else { return }
            await KeepTalkingSyncActuator.syncTranscriptLines(
                session: session,
                contextID: kt.config.contextID,
                with: node,
                generation: generation
            )(kt)
        }
    }

    private static func recoverAttachmentsInBackground(
        _ kt: KeepTalkingClient,
        with node: UUID,
        generation: UInt64
    ) {
        kt.trackBackgroundTask(priority: .background) { [weak client = kt] in
            guard
                !Task.isCancelled,
                let client,
                client.isConnectionLifecycleActive(generation)
            else { return }
            await recoverAttachments(client, with: node, generation: generation)
        }
    }

    private static func recoverAttachments(
        _ kt: KeepTalkingClient,
        with node: UUID,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, kt.isConnectionLifecycleActive(generation) else { return }
        if let avatars = try? await missingSuggestionAvatarBlobIDs()(kt) {
            guard !Task.isCancelled, kt.isConnectionLifecycleActive(generation) else { return }
            await KeepTalkingTransferActuator.requestBlobsIfMissing(
                avatars,
                in: kt.config.contextID
            )(kt)
        }
        guard
            !Task.isCancelled,
            kt.isConnectionLifecycleActive(generation),
            kt.config.recentAttachmentSyncLookback > 0
        else { return }
        await requestMissingAttachmentRecords(from: node)(kt)
        guard !Task.isCancelled, kt.isConnectionLifecycleActive(generation) else { return }
        do {
            try await KeepTalkingTransferActuator.requestRecentMissingAttachmentBlobs(
                in: kt.config.contextID,
                since: Date(timeIntervalSinceNow: -kt.config.recentAttachmentSyncLookback)
            )(kt)
        } catch {
            kt.debug("attachment recovery failed peer=\(node.uuidString.lowercased()) \(error.localizedDescription)")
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
