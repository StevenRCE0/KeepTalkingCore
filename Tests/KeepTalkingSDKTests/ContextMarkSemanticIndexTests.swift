import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct ContextMarkSemanticIndexTests {
    @Test("applying a peer's thread projection queues semantic reconciliation")
    func appliedProjectionQueuesReconciliation() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: store.database)

        let firstID = UUID()
        let first = KeepTalkingContextMessage(
            id: firstID,
            context: context,
            sender: .node(node: UUID()),
            content: "Previous topic",
            timestamp: Date(timeIntervalSince1970: 1)
        )
        let secondID = UUID()
        let second = KeepTalkingContextMessage(
            id: secondID,
            context: context,
            sender: .node(node: UUID()),
            content: "Current topic",
            timestamp: Date(timeIntervalSince1970: 2)
        )
        try await first.save(on: store.database)
        try await second.save(on: store.database)

        let main = KeepTalkingThread(
            context: context,
            startMessage: first,
            endMessage: nil,
            state: .contextMain
        )
        try await main.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: UUID()),
            identity: KeepTalkingIdentity(node: UUID(), localStore: store),
            transport: .unavailable
        )
        let probe = SignalRecorder<UUID>()
        client.semanticIndexReconciliations.observe { probe.record($0) }

        // What a peer's summary carries: the AI threading it derived from its
        // own turning points.
        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingMessagingActuator.applyTurningPointMarkThreading(
                [
                    .init(startMessageID: firstID, endMessageID: firstID, topicName: "Previous"),
                    .init(startMessageID: secondID, topicName: "Current"),
                ],
                in: contextID
            )(kt)

            await probe.waitForCount(1)
            await probe.settle()
            #expect(probe.snapshot == [contextID])
            let threads = try await KeepTalkingThread.query(on: store.database)
                .filter(\.$context.$id == contextID)
                .all()
            #expect(threads.count == 2)
            #expect(threads.contains { $0.state == .stored && $0.summary == "Previous" })
            #expect(threads.contains { $0.state == .contextMain && $0.summary == "Current" })
        }
    }

    @Test("semantic retry reloads newer persisted thread state after a partial failure")
    func retryReloadsPersistedThreads() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: store.database)

        let firstMessage = KeepTalkingContextMessage(
            context: context,
            sender: .node(node: UUID()),
            content: "The first discussion covered database migration strategies and rollback procedures in depth",
            timestamp: Date(timeIntervalSince1970: 1)
        )
        let secondMessage = KeepTalkingContextMessage(
            context: context,
            sender: .node(node: UUID()),
            content: "The second discussion explored semantic indexing approaches and document embedding pipelines",
            timestamp: Date(timeIntervalSince1970: 2)
        )
        try await firstMessage.save(on: store.database)
        try await secondMessage.save(on: store.database)

        let failingThreadID = UUID()
        let failingThread = KeepTalkingThread(
            id: failingThreadID,
            context: context,
            startMessage: firstMessage,
            endMessage: firstMessage,
            state: .stored
        )
        failingThread.summary = "Original"
        let otherThread = KeepTalkingThread(
            context: context,
            startMessage: secondMessage,
            endMessage: secondMessage,
            state: .stored
        )
        try await failingThread.save(on: store.database)
        try await otherThread.save(on: store.database)

        let semanticStore = FlakySemanticStore(failingOnceFor: failingThreadID)
        var firstPassFailed = false
        do {
            try await KeepTalkingOrchestrationActuator.reconcileContextThreads(
                contextID,
                semanticStore: semanticStore
            )(store.database)
        } catch {
            firstPassFailed = true
        }

        #expect(firstPassFailed)
        #expect(await semanticStore.documentCount() == 1)
        let failedThread = try #require(
            try await KeepTalkingThread.find(failingThreadID, on: store.database)
        )
        #expect(failedThread.semanticDocumentDigest == nil)

        failingThread.summary = "Persisted after failure"
        try await failingThread.save(on: store.database)

        try await KeepTalkingOrchestrationActuator.reconcileContextThreads(
            contextID,
            semanticStore: semanticStore
        )(store.database)

        #expect(await semanticStore.documentCount() == 2)
        let retriedText = try #require(await semanticStore.document(id: failingThreadID))
        #expect(retriedText.contains("Topic: Persisted after failure"))
        #expect(!retriedText.contains("Topic: Original"))
        let repairedThread = try #require(
            try await KeepTalkingThread.find(failingThreadID, on: store.database)
        )
        let repairedDigest = try #require(repairedThread.semanticDocumentDigest)

        repairedThread.summary = "Persisted after successful embed"
        try await repairedThread.save(on: store.database)

        try await KeepTalkingOrchestrationActuator.reconcileContextThreads(
            contextID,
            semanticStore: semanticStore
        )(store.database)

        let latestText = try #require(await semanticStore.document(id: failingThreadID))
        #expect(latestText.contains("Topic: Persisted after successful embed"))
        let latestThread = try #require(
            try await KeepTalkingThread.find(failingThreadID, on: store.database)
        )
        #expect(latestThread.semanticDocumentDigest != repairedDigest)
    }
}

private struct SimulatedSemanticFailure: Error {}

private actor FlakySemanticStore: KeepTalkingSemanticStore {
    private let failingThreadID: UUID
    private var shouldFail = true
    private var documents: [UUID: String] = [:]

    init(failingOnceFor threadID: UUID) {
        failingThreadID = threadID
    }

    func indexThread(id: UUID, text: String) throws {
        if id == failingThreadID, shouldFail {
            shouldFail = false
            throw SimulatedSemanticFailure()
        }
        documents[id] = text
    }

    func updateThread(id: UUID, text: String) {
        documents[id] = text
    }

    func removeThread(id: UUID) {
        documents[id] = nil
    }

    func search(
        query: String,
        topK: Int,
        threshold: Float?
    ) -> [KeepTalkingSemanticSearchResult] {
        []
    }

    func reset() {
        documents = [:]
    }

    func documentCount() -> Int {
        documents.count
    }

    func allDocuments() -> [(id: UUID, text: String)] {
        documents.map { ($0.key, $0.value) }
    }

    func document(id: UUID) -> String? {
        documents[id]
    }
}
