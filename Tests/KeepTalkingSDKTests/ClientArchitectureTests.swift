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

            try await KeepTalkingTrustActuator.upsertTrustInvitation(
                contextID: contextID,
                inviterNodeID: nodeID,
                recipientNodeID: peerID,
                direction: .outgoing
            )(database)
            #expect(
                try await KeepTalkingTrustActuator.pendingOutgoingTrustInvitation(
                    from: nodeID,
                    to: peerID,
                    in: contextID
                )(database) != nil
            )

            let doc = try await KeepTalkingOrchestrationActuator.threadDocumentText(for: thread)(database)
            #expect(doc == "hello scope")
        }
    }

    @Test("ActionCatalog early-arrival result is buffered and returned to subsequent waiter")
    func actionCatalogEarlyArrivalWakesSubsequentWaiter() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let nodeID = UUID()
        let peerID = UUID()
        let requestID = UUID()

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            localStore: store
        )

        let earlyResult = KeepTalkingActionCatalogResult(
            requestID: requestID,
            contextID: contextID,
            callerNodeID: nodeID,
            targetNodeID: peerID,
            items: [],
            isError: false,
            errorMessage: "early-arrival"
        )

        try await withKeepTalkingClient(client.context) { kt in
            #expect(
                !KeepTalkingActionsActuator.resolvePendingActionCatalogResult(earlyResult)(kt)
            )

            let resolved = try await KeepTalkingActionsActuator.waitForActionCatalogResult(
                requestID: requestID,
                timeoutSeconds: 2
            )(kt)
            #expect(resolved.requestID == requestID)
            #expect(resolved.errorMessage == "early-arrival")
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
            localStore: store,
            keychain: keychain
        )

        let secret = try await withKeepTalkingClient(client.context) { kt in
            let created = try await KeepTalkingContextActuator.createContext(
                contextID: contextID,
                named: "ScopedClient"
            )(kt.database)
            #expect(created.id == contextID)
            return try await KeepTalkingNodesActuator.ensureGroupChatSecret(for: contextID)(kt)
        }
        #expect(!secret.isEmpty)
        try await withKeepTalkingClient(client.context) { kt in
            let reloaded = try await KeepTalkingNodesActuator.loadGroupChatSecret(for: contextID)(kt)
            #expect(reloaded == secret)
        }
    }

    @Test("disconnect fails pending trust requests and cancels in-flight incoming action calls")
    func disconnectFailsTrustAndCancelsInFlightIncoming() async throws {
        let multiplexer = FakeMultiplexer()
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let contextID = UUID()
        let nodeID = UUID()
        let peerID = UUID()

        try await KeepTalkingNode(id: nodeID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            transport: multiplexer.transport,
            localStore: store,
            keychain: keychain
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

        try await withKeepTalkingClient(client.context) { kt in
            let trustTask = Task {
                try await KeepTalkingTrustActuator.requestTrust(with: peerID, in: contextID)(kt)
            }

            // Let the requestTrust Task send its trustRequest frame and register in TrustHandshakeCoordinator.
            for _ in 0..<50 {
                if multiplexer.current?.envelopes.contains(where: { $0.kind == .trustRequest }) == true {
                    break
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }

            client.disconnect()

            do {
                _ = try await trustTask.value
                Issue.record("Expected KeepTalkingClientError.clientDisconnected")
            } catch KeepTalkingClientError.clientDisconnected {
                // expected
            }

            let incomingResult = await inFlightTask.value
            #expect(incomingResult.isError)
            #expect(observedCancel.withLockedValue { $0 })
        }
    }

    @Test("cancelling requestTrust unwinds promptly with CancellationError")
    func requestTrustCancellationUnwindsPromptly() async throws {
        let multiplexer = FakeMultiplexer()
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let contextID = UUID()
        let nodeID = UUID()
        let peerID = UUID()

        try await KeepTalkingNode(id: nodeID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            transport: multiplexer.transport,
            localStore: store,
            keychain: keychain
        )
        try await KeepTalkingContextActuator.createContext(
            contextID: contextID,
            named: "CancelTrustTest"
        )(store.database)
        try await client.connect()
        defer { client.disconnect() }

        try await withKeepTalkingClient(client.context) { kt in
            let trustTask = Task {
                try await KeepTalkingTrustActuator.requestTrust(with: peerID, in: contextID)(kt)
            }

            for _ in 0..<50 {
                if multiplexer.current?.envelopes.contains(where: { $0.kind == .trustRequest }) == true {
                    break
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }

            trustTask.cancel()

            await #expect(throws: CancellationError.self) {
                _ = try await trustTask.value
            }
        }
    }

    @Test("concurrent handler and configuration updates converge cleanly")
    func concurrentHandlerUpdatesConverge() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: UUID()),
            localStore: store
        )

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<40 {
                group.addTask {
                    client.localVoiceAgentName = "agent-\(idx)"
                    client.setSemanticSearchCallback { _, _ in [] }
                    client.setActionApprovalHandler { _, _, _ in idx.isMultiple(of: 2) }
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
        client.setActionApprovalHandler(nil)

        #expect(client.localVoiceAgentName == "final-agent")
        #expect(client.semanticSearchCallback == nil)
        #expect(client.actionApprovalHandler == nil)
    }
}
