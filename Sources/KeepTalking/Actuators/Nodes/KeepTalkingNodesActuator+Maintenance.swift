import Foundation

/// What kicked off a maintenance pass. Maintenance maps each trigger to a
/// set of tasks, so passive/triggered upkeep lives in ONE place.
enum ContextMaintenanceTrigger: Sendable {
    /// The client just finished connecting its transport.
    case connected
    /// A peer became reachable.
    case nodeOnline(node: UUID)
    /// Periodic heartbeat tick.
    case heartbeat
}

extension KeepTalkingNodesActuator {
    private static let maintenanceHeartbeatSeconds: TimeInterval = 30

    private static func maintenanceIsActive(
        _ kt: KeepTalkingClientContext,
        _ generation: UInt64
    ) -> Bool {
        !Task.isCancelled && kt.client.isConnectionLifecycleActive(generation)
    }

    // MARK: - Loop lifecycle

    @KeepTalkingOperation
    private static func makeMaintenanceTask(
        _ kt: KeepTalkingClientContext,
        generation: UInt64
    ) -> Task<Void, Never> {
        Task { [weak client = kt.client] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    for: .seconds(maintenanceHeartbeatSeconds)
                )
                guard
                    !Task.isCancelled,
                    let client,
                    client.isConnectionActive(generation)
                else { break }

                await dispatchMaintenance(.heartbeat, generation: generation)(client.context)
            }
        }
    }

    // MARK: - Dispatch

    /// Run the task set for `trigger`.
    @KeepTalkingOperation
    private static func dispatchMaintenance(
        _ kt: KeepTalkingClientContext,
        _ trigger: ContextMaintenanceTrigger,
        generation: UInt64
    ) async {
        guard maintenanceIsActive(kt, generation) else { return }
        switch trigger {
            case .connected:
                await broadcastLocalNodeState(reason: "connect")(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(kt)

            case .nodeOnline(let node):
                guard node != kt.config.node else { return }
                kt.connection.sweepPresence()
                kt.client.debug("peer connected node=\(node.uuidString.lowercased())")
                await broadcastLocalNodeState(
                    reason: "peer-connect node=\(node.uuidString.lowercased())"
                )(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                reassertActiveVoiceCall()(kt)
                await KeepTalkingSyncActuator.syncCurrentContext(
                    with: node,
                    generation: generation
                )(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                await syncOngoingTranscripts(
                    kt,
                    with: node,
                    generation: generation
                )
                guard maintenanceIsActive(kt, generation) else { return }
                await KeepTalkingMessagingActuator.drainOutbox()(kt)
                guard maintenanceIsActive(kt, generation) else { return }
                recoverAttachmentsInBackground(kt, with: node, generation: generation)
                guard maintenanceIsActive(kt, generation) else { return }
                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)

            case .heartbeat:
                await runHeartbeatMaintenance(kt, generation: generation)
        }
    }

    // MARK: - Heartbeat task set

    private static func runHeartbeatMaintenance(
        _ kt: KeepTalkingClientContext,
        generation: UInt64
    ) async {
        let peers = kt.client.onlineNodeIDs().filter { $0 != kt.config.node }
        for peer in peers {
            guard maintenanceIsActive(kt, generation) else { return }
            await KeepTalkingSyncActuator.syncCurrentContext(
                with: peer,
                generation: generation
            )(kt.context)
            guard maintenanceIsActive(kt, generation) else { return }
            await syncOngoingTranscripts(
                kt,
                with: peer,
                generation: generation
            )
            guard maintenanceIsActive(kt, generation) else { return }
            recoverAttachmentsInBackground(kt, with: peer, generation: generation)
        }
        guard maintenanceIsActive(kt, generation) else { return }
        if !peers.isEmpty {
            await KeepTalkingWorkspaceActuator.reconcileWorkspaceStages()(kt.context)
            guard maintenanceIsActive(kt, generation) else { return }
        }
        await KeepTalkingVoiceActuator.sweepStaleVoiceCalls()(kt.context)
    }

    // MARK: - Task bodies

    @KeepTalkingOperation
    private static func reassertActiveVoiceCall(_ kt: KeepTalkingClientContext) {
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
        _ kt: KeepTalkingClientContext,
        with node: UUID,
        generation: UInt64
    ) async {
        let sessions = KeepTalkingVoiceActuator.ongoingVoiceSessionIDs(
            in: kt.config.contextID
        )(kt.context)
        guard !sessions.isEmpty else { return }
        for session in sessions {
            guard maintenanceIsActive(kt, generation) else { return }
            await KeepTalkingSyncActuator.syncTranscriptLines(
                session: session,
                contextID: kt.config.contextID,
                with: node,
                generation: generation
            )(kt.context)
        }
    }

    private static func recoverAttachmentsInBackground(
        _ kt: KeepTalkingClientContext,
        with node: UUID,
        generation: UInt64
    ) {
        kt.client.trackBackgroundTask(priority: .background) { [weak client = kt.client] in
            guard
                !Task.isCancelled,
                let client,
                client.isConnectionLifecycleActive(generation)
            else { return }
            await recoverAttachments(client.context, with: node, generation: generation)
        }
    }

    private static func recoverAttachments(
        _ kt: KeepTalkingClientContext,
        with node: UUID,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, kt.client.isConnectionLifecycleActive(generation) else { return }
        if let avatars = try? await missingSuggestionAvatarBlobIDs()(kt) {
            guard !Task.isCancelled, kt.client.isConnectionLifecycleActive(generation) else { return }
            await KeepTalkingTransferActuator.requestBlobsIfMissing(
                avatars,
                in: kt.config.contextID
            )(kt.context)
        }
        guard
            !Task.isCancelled,
            kt.client.isConnectionLifecycleActive(generation),
            kt.config.recentAttachmentSyncLookback > 0
        else { return }
        let since = Date(timeIntervalSinceNow: -kt.config.recentAttachmentSyncLookback)
        do {
            try await KeepTalkingTransferActuator.requestRecentMissingAttachmentRecords(
                in: kt.config.contextID,
                since: since,
                from: node
            )(kt.context)
            guard !Task.isCancelled, kt.client.isConnectionLifecycleActive(generation) else { return }
            try await KeepTalkingTransferActuator.requestRecentMissingAttachmentBlobs(
                in: kt.config.contextID,
                since: since
            )(kt.context)
        } catch is CancellationError {
            return
        } catch {
            kt.client.debug(
                "attachment recovery failed peer=\(node.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
    }
}
