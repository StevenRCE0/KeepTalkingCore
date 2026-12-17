import Foundation
import NIOConcurrencyHelpers

/// A followed conversation, for as long as it's followed. It stores what
/// arrives, answers syncs and catches up whenever no client is active in it.
final class KeepTalkingBackgroundConversation: KeepTalkingReceivingContext {
    let identity: KeepTalkingIdentity
    let config: KeepTalkingConfig
    let signals: KeepTalkingClientSignals
    let sync: KeepTalkingSyncExchange
    let onLog: KeepTalkingClient.LogHandler?
    private weak let conversations: KeepTalkingFollowedConversations?

    private let running = NIOLockedValueBox<[UUID: Task<Void, Never>]>([:])

    var contextID: UUID { config.contextID }

    init(config: KeepTalkingConfig, conversations: KeepTalkingFollowedConversations) {
        self.config = config
        self.conversations = conversations
        identity = conversations.identity
        sync = conversations.identity.syncExchange(for: config.contextID)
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
        if let client = conversations?.activeClient(in: contextID) { return client.blobArrived(blobID, in: contextID) }
        signals.blobAvailabilityChanges.send(.init(contextID: contextID, blobID: blobID))
    }

    func threadSyncedMessages() async throws {
        try await conversations?.activeClient(in: contextID)?.threadSyncedMessages()
    }

    func open() {
        _ = sync.open()
    }

    /// Ends its syncs. What it's still storing carries on.
    func close() {
        let tasks = running.withLockedValue { running in
            defer { running = [:] }
            return running.values
        }
        tasks.forEach { $0.cancel() }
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
        running.withLockedValue { running in
            running[id] = Task { [weak self] in
                await self?.catchUp(with: nodes, arrived: arrived)
                self?.running.withLockedValue { _ = $0.removeValue(forKey: id) }
            }
        }
    }

    private func catchUp(with nodes: Set<UUID>, arrived: Bool) async {
        await withKeepTalkingClient(self, lane: .background) { kt in
            for node in nodes { await KeepTalkingNodesActuator.sync(with: node, greeting: arrived)(kt) }
        }
    }
}
