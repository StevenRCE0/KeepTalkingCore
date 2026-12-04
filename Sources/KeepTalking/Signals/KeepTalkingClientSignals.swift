import Foundation

public final class KeepTalkingClientSignals: Sendable {
    public let envelopes = KeepTalkingSignal<any KeepTalkingEnvelope>()
    public let blobAvailabilityChanges = KeepTalkingSignal<KeepTalkingBlobAvailabilityChange>()
    public let trustEstablishments = KeepTalkingSignal<KeepTalkingTrustEstablishment>()
    public let grantCommits = KeepTalkingSignal<[KeepTalkingGrantCommit]>()
    public let contextSyncEvents = KeepTalkingSignal<KeepTalkingContextSyncEvent>()
    public let sideNoteChanges = KeepTalkingSignal<UUID>()
    public let messageDeletions = KeepTalkingSignal<KeepTalkingMessageDeletion>()
    public let threadChanges = KeepTalkingSignal<UUID>()
    public let semanticIndexReconciliations = KeepTalkingSignal<UUID>()
    public let mappingChanges = KeepTalkingSignal<Void>()
    public let actionCallActivities = KeepTalkingSignal<KeepTalkingActionCallActivity>()
    public let agentRunCompletions = KeepTalkingSignal<KeepTalkingAgentRunCompletion>()
    public let agentTurnSuspensions = KeepTalkingSignal<KeepTalkingAgentTurnSuspension>()
    public let agentTurnResumptions = KeepTalkingSignal<KeepTalkingAgentTurnResumption>()
    public let voiceTranscriptLines = KeepTalkingSignal<KeepTalkingVoiceCallTranscriptLinePayload>()
    public let log = KeepTalkingSignal<String>()
    public let executorRegistration = KeepTalkingStateSignal<KeepTalkingExecutorRegistration>(.idle)

    public let lifecycle = KeepTalkingStateSignal<KeepTalkingClientLifecycle>(
        .init(phase: .idle, generation: 0, transport: .offline, cause: .initial)
    )
    public let presence = KeepTalkingStateSignal<KeepTalkingClientPresence>(
        .init(onlineNodeIDs: [], change: .reset)
    )
    public let transportStats = KeepTalkingStateSignal<KeepTalkingRuntimeStats>(.zero)
    public let agentRuns = KeepTalkingStateSignal<[KeepTalkingAgentRunSnapshot]>([])
    public let voiceCallPresenceByContext = KeepTalkingStateSignal<
        [UUID: Set<KeepTalkingVoiceCallPresenceRegistry.Participant>]
    >([:])
    public let workspaceFollowMode = KeepTalkingStateSignal<KeepTalkingWorkspaceFollowMode>(.free)
    public let workspaceChanges = KeepTalkingSignal<KeepTalkingWorkspaceChange>()
    public let workspaceStages = KeepTalkingSignal<KeepTalkingWorkspacePendingStage>()
    public let workspaceViewports = KeepTalkingSignal<KeepTalkingWorkspaceViewportUpdate>()
    public let workspaceCatalogChanges = KeepTalkingSignal<UUID>()

    public init() {}
}
