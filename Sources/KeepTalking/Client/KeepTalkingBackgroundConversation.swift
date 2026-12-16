import Foundation
import NIOConcurrencyHelpers

/// A followed conversation, for when no client has it open: it stores what
/// arrives, answers syncs and catches up.
final class KeepTalkingBackgroundConversation: KeepTalkingReceivingContext {
    let identity: KeepTalkingIdentity
    let config: KeepTalkingConfig
    let signals: KeepTalkingClientSignals
    let sync = KeepTalkingSyncExchange()
    let onLog: KeepTalkingClient.LogHandler?
    private weak let conversations: KeepTalkingFollowedConversations?

    private struct State {
        var generation: UInt64 = 0
        var catchUps: [UUID: Task<Void, Never>] = [:]
    }

    private let state = NIOLockedValueBox(State())

    var contextID: UUID { config.contextID }

    init(config: KeepTalkingConfig, conversations: KeepTalkingFollowedConversations) {
        self.config = config
        self.conversations = conversations
        identity = conversations.identity
        signals = conversations.signals
        onLog = { [log = conversations.signals.log] in log.send($0) }
    }

    func send(_ envelope: any KeepTalkingEnvelope) throws {
        guard let attachment = conversations?.attachment(for: contextID) else {
            throw KeepTalkingTransportError.notAttached
        }
        try attachment.send(envelope)
    }

    func onlineNodeIDs() -> Set<UUID> {
        (conversations?.onlineNodeIDs(in: contextID) ?? []).union([config.node])
    }

    @discardableResult
    func trackBackgroundTask(
        priority: TaskPriority?, _ operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task(priority: priority, operation: operation)
    }

    func blobArrived(_ blobID: String, in contextID: UUID) {
        signals.blobAvailabilityChanges.send(.init(contextID: contextID, blobID: blobID))
    }

    func threadSyncedMessages() async throws {}

    // MARK: - Taking over from a client, and handing over to one

    func resume() {
        let generation = state.withLockedValue { state in
            state.generation += 1
            return state.generation
        }
        sync.open(generation: generation)
        catchUp()
        Task { await KeepTalkingMessagingActuator.drainOutbox()(self) }
    }

    /// Ends its syncs. What it's still storing carries on.
    func pause() {
        let catchUps = state.withLockedValue { state in
            defer { state.catchUps = [:] }
            state.generation += 1
            return state.catchUps.values
        }
        catchUps.forEach { $0.cancel() }
        sync.close(error: KeepTalkingClientError.clientDisconnected)
    }

    func receive(_ envelope: any KeepTalkingEnvelope) {
        Task {
            do {
                if try await KeepTalkingTransferActuator.receivingHandlers.handle(envelope, self) == true {
                    signals.envelopes.send(envelope)
                }
            } catch {
                debug("failed storing \(envelope.kind.rawValue): \(error.localizedDescription)")
            }
        }
    }

    /// Syncs with `nodes`, or with everyone online.
    func catchUp(with nodes: Set<UUID>? = nil, arrived: Bool = false) {
        let nodes = nodes ?? onlineNodeIDs().subtracting([config.node])
        guard !nodes.isEmpty else { return }
        let id = UUID()
        state.withLockedValue { state in
            let generation = state.generation
            state.catchUps[id] = Task { [weak self] in
                await self?.catchUp(with: nodes, arrived: arrived, generation: generation)
                self?.state.withLockedValue { _ = $0.catchUps.removeValue(forKey: id) }
            }
        }
    }

    private func catchUp(with nodes: Set<UUID>, arrived: Bool, generation: UInt64) async {
        await withKeepTalkingClient(self, lane: .background) { kt in
            for (index, node) in nodes.enumerated() {
                guard kt.sync.isOpen(generation) else { return }
                await kt.catchUps.run(with: node, for: kt.contextID) {
                    guard !Task.isCancelled else { return }
                    if arrived, index == 0 { await KeepTalkingNodesActuator.greet(nodes)(kt) }
                    guard kt.onlineNodeIDs().contains(node) else { return }
                    await KeepTalkingSyncActuator.syncCurrentContext(with: node, generation: generation)(kt)
                    await KeepTalkingNodesActuator.requestMissingAttachmentRecords(from: node)(kt)
                }
            }
        }
    }
}
