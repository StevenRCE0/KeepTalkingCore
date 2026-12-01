import Foundation

/// What kicked off a maintenance pass. ContextMaintenance maps each trigger to a
/// set of tasks, so the passive/triggered upkeep (sync, attachment recovery,
/// stale-call sweep, presence re-broadcast, transcript backfill) lives in ONE
/// place instead of scattered across `connect()`, `handlePeerConnect`, and the
/// sync controller.
enum ContextMaintenanceTrigger: Sendable {
    /// The client just finished connecting its transport.
    case connected
    /// A peer became reachable.
    case nodeOnline(node: UUID)
    /// Periodic heartbeat tick.
    case heartbeat
}

// ContextMaintenance — the dispatcher. `dispatchMaintenance(_:)` is the single
// entry point; the trigger decides which tasks run. transcriptSyncing is gated on
// an ongoing voice session (no passive heartbeat of its own — it only rides a
// trigger when a call is actually happening).
extension KeepTalkingClient {
    private static let maintenanceHeartbeatSeconds: TimeInterval = 30

    private func maintenanceIsActive(_ generation: UInt64) -> Bool {
        !Task.isCancelled && isConnectionLifecycleActive(generation)
    }

    // MARK: - Loop lifecycle

    func makeMaintenanceTask(generation: UInt64) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    for: .seconds(Self.maintenanceHeartbeatSeconds)
                )
                guard !Task.isCancelled,
                    self?.isConnectionActive(generation) == true
                else { break }
                await self?.dispatchMaintenance(
                    .heartbeat,
                    generation: generation
                )
            }
        }
    }

    // MARK: - Dispatch

    /// Run the task set for `trigger`. The one place that decides what upkeep
    /// happens, and when.
    func dispatchMaintenance(
        _ trigger: ContextMaintenanceTrigger,
        generation: UInt64
    ) async {
        guard maintenanceIsActive(generation) else { return }

        switch trigger {
            case .connected:
                await broadcastLocalNodeState(reason: "connect")
                guard maintenanceIsActive(generation) else { return }
                await reconcileStaleContinuations()

            case .nodeOnline(let node):
                guard node != config.node else { return }
                connection.sweepPresence()
                debug("peer connected node=\(node.uuidString.lowercased())")
                await broadcastLocalNodeState(
                    reason: "peer-connect node=\(node.uuidString.lowercased())"
                )
                guard maintenanceIsActive(generation) else { return }
                reassertActiveVoiceCall()
                // contextSyncing, then (if a call is live) transcriptSyncing, then
                // attachment recovery — then a fresh channel is the headline cue to
                // drain the outbox.
                await syncCurrentContext(
                    with: node,
                    generation: generation
                )
                guard maintenanceIsActive(generation) else { return }
                await syncOngoingTranscripts(
                    with: node,
                    generation: generation
                )
                guard maintenanceIsActive(generation) else { return }
                await drainOutbox()
                guard maintenanceIsActive(generation) else { return }
                recoverAttachmentsInBackground(with: node, generation: generation)
                guard maintenanceIsActive(generation) else { return }
                await broadcastWorkspaceStages()

            case .heartbeat:
                await runHeartbeatMaintenance(generation: generation)
        }
    }

    // MARK: - Heartbeat task set

    /// Periodic upkeep: re-reconcile with every online peer (contextSyncing +
    /// gated transcriptSyncing + attachment recovery), then sweep stale voice
    /// calls (the passive seal backstop).
    private func runHeartbeatMaintenance(generation: UInt64) async {
        let peers = onlineNodeIDs().filter { $0 != config.node }
        for peer in peers {
            guard maintenanceIsActive(generation) else { return }
            await syncCurrentContext(
                with: peer,
                generation: generation
            )
            guard maintenanceIsActive(generation) else { return }
            await syncOngoingTranscripts(
                with: peer,
                generation: generation
            )
            guard maintenanceIsActive(generation) else { return }
            recoverAttachmentsInBackground(with: peer, generation: generation)
        }
        guard maintenanceIsActive(generation) else { return }
        await sweepStaleVoiceCalls()
    }

    // MARK: - Task bodies (centralized from the scattered call sites)

    /// Re-announce our live voice call to a (re)connected peer so its presence
    /// set repopulates — also the "feedback" that answers a peer's end-probe
    /// during sealing (see `handleVoiceCallEndedProbe`). Stamps the shared
    /// session id.
    func reassertActiveVoiceCall() {
        guard let activeVoiceSession else { return }
        let payload = KeepTalkingVoiceCallStartedPayload(
            from: config.node,
            contextID: config.contextID,
            sessionID: activeVoiceSession.sessionID
        )
        do {
            try sendEnvelope(payload)
        } catch {
            onLog?("failed to send voice call started: \(error)")
        }
    }

    /// transcriptSyncing, gated: only when a voice session is ongoing in this
    /// context (hybrid detection). No call ⇒ nothing happens — the "no passive
    /// heartbeat for transcripts" rule.
    private func syncOngoingTranscripts(
        with node: UUID,
        generation: UInt64
    ) async {
        let sessions = ongoingVoiceSessionIDs(in: config.contextID)
        guard !sessions.isEmpty else { return }
        for session in sessions {
            guard maintenanceIsActive(generation) else { return }
            await syncTranscriptLines(
                session: session,
                contextID: config.contextID,
                with: node,
                generation: generation
            )
        }
    }

    /// Fire-and-forget the attachment recovery so it never blocks the rest of a
    /// maintenance pass (the outbox drain, the next peer's sync), while still
    /// tracking it against disconnect and lifecycle generation.
    private func recoverAttachmentsInBackground(with node: UUID, generation: UInt64) {
        trackBackgroundTask(priority: .background) { [weak client = self] in
            guard !Task.isCancelled,
                let client,
                client.isConnectionLifecycleActive(generation)
            else { return }
            await client.recoverAttachments(with: node, generation: generation)
        }
    }

    /// Recover attachment records (orphans) then missing blob bytes, and the
    /// avatars of shared aliases whose blobs haven't arrived. Extracted from
    /// `syncCurrentContext` so it's a first-class maintenance task that also
    /// runs on the heartbeat, not just on connect.
    private func recoverAttachments(with node: UUID, generation: UInt64) async {
        guard !Task.isCancelled, isConnectionLifecycleActive(generation) else { return }
        if let avatars = try? await missingSuggestionAvatarBlobIDs() {
            guard !Task.isCancelled, isConnectionLifecycleActive(generation) else { return }
            await requestBlobsIfMissing(avatars, in: config.contextID)
        }
        guard !Task.isCancelled, isConnectionLifecycleActive(generation),
            config.recentAttachmentSyncLookback > 0
        else { return }
        let since = Date(timeIntervalSinceNow: -config.recentAttachmentSyncLookback)
        do {
            try await requestRecentMissingAttachmentRecords(
                in: config.contextID,
                since: since,
                from: node
            )
            guard !Task.isCancelled, isConnectionLifecycleActive(generation) else { return }
            try await requestRecentMissingAttachmentBlobs(
                in: config.contextID,
                since: since
            )
        } catch is CancellationError {
            return
        } catch {
            debug(
                "attachment recovery failed peer=\(node.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
    }
}
