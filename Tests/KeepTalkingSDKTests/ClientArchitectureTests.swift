import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

struct ClientArchitectureTests {
    @Test("database operations run on the scope they are applied to")
    func databaseOperationsRunOnAppliedScope() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let nodeID = UUID()
        let peerID = UUID()

        try await withDatabase(store.database) { database in
            let context = try await KeepTalkingContextActuator.createContext(
                contextID: contextID,
                named: "Ops"
            )(database)
            #expect(context.id == contextID)
            #expect(
                try await KeepTalkingNodesActuator.alias(for: .context(contextID))(database) == "Ops"
            )

            try await KeepTalkingNodesActuator.setAlias("CoreOps", for: .context(contextID))(database)
            #expect(
                try await KeepTalkingNodesActuator.alias(for: .context(contextID))(database) == "CoreOps"
            )

            try await KeepTalkingNode(id: nodeID).save(on: store.database)
            let message = KeepTalkingContextMessage(
                context: context,
                sender: .node(node: nodeID),
                content: "hello scope"
            )
            try await message.save(on: store.database)
            let thread = KeepTalkingThread(
                context: context,
                startMessage: message,
                endMessage: message,
                state: .stored
            )
            try await thread.save(on: store.database)

            #expect(try await KeepTalkingMessagingActuator.messageCount(in: contextID)(database) == 1)
            let contextIDs = try await KeepTalkingMessagingActuator.allIDs(of: KeepTalkingContext.self)(database)
            #expect(contextIDs.contains(contextID))

            try await KeepTalkingNodesActuator.stagePeerIntent(
                node: peerID,
                host: nodeID,
                in: contextID
            )(database)
            #expect(
                try await KeepTalkingNodesActuator.peerIntents(in: contextID)(database).map(\.nodeID) == [peerID]
            )

            let doc = try await KeepTalkingOrchestrationActuator.threadDocumentText(for: thread)(database)
            #expect(doc == "hello scope")
        }
    }

    @Test("client operations run on the scope they are applied to")
    func clientOperationsRunOnAppliedScope() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let contextID = UUID()
        let nodeID = UUID()
        try await KeepTalkingNode(id: nodeID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            identity: KeepTalkingIdentity(node: nodeID, localStore: store, keychain: keychain),
            transport: .unavailable
        )

        let secret = try await withKeepTalkingClient(client) { kt in
            let created = try await KeepTalkingContextActuator.createContext(
                contextID: contextID,
                named: "ScopedClient"
            )(kt.database)
            #expect(created.id == contextID)
            return try await KeepTalkingNodesActuator.ensureGroupChatSecret(for: contextID)(kt)
        }
        #expect(!secret.isEmpty)
        try await withKeepTalkingClient(client) { kt in
            let reloaded = try await KeepTalkingNodesActuator.loadGroupChatSecret(for: contextID)(kt)
            #expect(reloaded == secret)
        }
    }

    @Test("a conversation disconnect leaves in-flight incoming action calls running")
    func disconnectLeavesInFlightIncoming() async throws {
        let multiplexer = FakeMultiplexer()
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let contextID = UUID()
        let nodeID = UUID()
        let peerID = UUID()

        try await KeepTalkingNode(id: nodeID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            identity: KeepTalkingIdentity(node: nodeID, localStore: store, keychain: keychain),
            transport: multiplexer.transport
        )
        try await KeepTalkingContextActuator.createContext(
            contextID: contextID,
            named: "DisconnectTest"
        )(store.database)
        try await client.connect()

        let observedCancel = NIOLockedValueBox(false)
        let incomingRequest = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: peerID,
            targetNodeID: nodeID,
            call: KeepTalkingActionCall(action: UUID(), arguments: [:])
        )
        let decision = client.actionCallCoordinator.beginOrJoinIncoming(request: incomingRequest) {
            Task<KeepTalkingActionCallResult, Never> {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    observedCancel.withLockedValue { $0 = error is CancellationError }
                }
                return KeepTalkingActionsActuator.actionCallCancelledResult(incomingRequest)
            }
        }
        guard case .started(let inFlightTask) = decision else {
            Issue.record("Expected incoming task to start")
            return
        }

        client.disconnect()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!observedCancel.withLockedValue { $0 })

        inFlightTask.cancel()
        _ = await inFlightTask.value
        #expect(observedCancel.withLockedValue { $0 })
    }

    @Test("clients of one identity share its executors and blob stores")
    func clientsShareOneIdentity() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let node = UUID()
        let identity = KeepTalkingIdentity(
            node: node,
            localStore: store,
            keychain: KeepTalkingInMemoryKeychainStore()
        )
        let first = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: node),
            identity: identity,
            transport: .unavailable
        )
        let second = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: node),
            identity: identity,
            transport: .unavailable
        )
        #expect(first.mcpManager === second.mcpManager)
        #expect(first.skillManager === second.skillManager)
        #expect(first.filesystemActionManager === second.filesystemActionManager)
        #expect(first.oneTimeBlobOutbox === second.oneTimeBlobOutbox)
        #expect(first.oneTimeBlobAssembler === second.oneTimeBlobAssembler)
        #expect(first.stagedFileStore === second.stagedFileStore)
        #expect(first.identity === second.identity)
        let alone = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: node),
            identity: KeepTalkingIdentity(node: node, localStore: store),
            transport: .unavailable
        )
        #expect(alone.mcpManager !== first.mcpManager)
        for client in [first, second, alone] { await client.awaitStartupWork() }
        await store.shutdown()
    }

    @Test("concurrent handler and configuration updates converge cleanly")
    func concurrentHandlerUpdatesConverge() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: UUID()),
            identity: KeepTalkingIdentity(node: UUID(), localStore: store),
            transport: .unavailable
        )

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<40 {
                group.addTask {
                    client.localVoiceAgentName = "agent-\(idx)"
                    client.setSemanticSearchCallback { _, _ in [] }
                    client.setACPAuthHandler { _, _ in .cancelled }
                    #if os(macOS)
                    client.setActionCreationApprovalHandler { _ in
                        (approved: false, duration: .once)
                    }
                    #endif
                }
            }
        }

        client.localVoiceAgentName = "final-agent"
        client.setSemanticSearchCallback(nil)

        #expect(client.localVoiceAgentName == "final-agent")
        #expect(client.semanticSearchCallback == nil)
    }
}
