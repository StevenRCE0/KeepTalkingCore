import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

@Suite("What another store on the same file writes reaches the owner's signals")
struct GuestStoreTests {
    private struct Fixture {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        let app: KeepTalkingModelStore
        let context = KeepTalkingContext(id: UUID())
        let sender = UUID()

        var contextID: UUID { context.id! }
        var folder: URL { URL(filePath: url.path + KeepTalkingMutationMailbox.suffix) }
        var posted: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

        init() async throws {
            app = try await KeepTalkingModelStore.make(databaseURL: url, role: .owner)
            try await context.save(on: app.database)
            try await message("before", at: 1).save(on: app.database)
        }

        func guest() async throws -> KeepTalkingModelStore {
            try await KeepTalkingModelStore.make(databaseURL: url, role: .guest)
        }

        func message(_ content: String, at time: Double, id: UUID = UUID()) -> KeepTalkingContextMessage {
            KeepTalkingContextMessage(
                id: id, context: context, sender: .node(node: sender), content: content,
                timestamp: Date(timeIntervalSince1970: time))
        }

        func receive(_ message: KeepTalkingContextMessage, in store: KeepTalkingModelStore) async throws -> Bool {
            try await KeepTalkingMessagingActuator.storeIncomingMessages(
                [message], in: contextID, localNodeID: UUID())(store.database)
        }

        func openWindow() async throws -> KeepTalkingMessageWindow {
            let window = KeepTalkingStoredSignals(store: app).messages(in: contextID)
            try await window.show(.latest)
            return window
        }
    }

    @Test("a message a push stored shows in an open chat by itself, though the live copy writes nothing")
    func pushedMessageShows() async throws {
        let fixture = try await Fixture()
        let window = try await fixture.openWindow()
        let service = try await fixture.guest()
        let id = UUID()
        #expect(try await fixture.receive(fixture.message("pushed", at: 2, id: id), in: service))
        for _ in 0..<200 where window.messages.current.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.messages.current.map(\.content) == ["before", "pushed"])
        #expect(try await !fixture.receive(fixture.message("pushed", at: 2, id: id), in: fixture.app))
        #expect(fixture.posted.isEmpty)
    }

    @Test("a guest names the rows it wrote, and catching up covers them without waiting to be told")
    func exactRows() async throws {
        let fixture = try await Fixture()
        let window = try await fixture.openWindow()
        let start = fixture.app.rowLog.missed(in: [KeepTalkingContextMessage.schema], since: nil).cursor
        let row = fixture.message("pushed", at: 2)
        let service = try await fixture.guest()
        try await row.save(on: service.database)
        await service.shutdown()
        let missed = fixture.app.rowLog.missed(in: [KeepTalkingContextMessage.schema], since: start).changes
        #expect(missed[KeepTalkingContextMessage.self] == .rows([row.id!]))
        try await window.messages.caughtUp()
        #expect(window.messages.current.map(\.content) == ["before", "pushed"])
    }

    @Test("notes wait for an owner that isn't running, and one that can't be read counts as everything")
    func waitingAndUnreadable() async throws {
        let fixture = try await Fixture()
        await fixture.app.shutdown()
        let url = URL(filePath: fixture.url.path + "-later.sqlite")
        let guest = try await KeepTalkingModelStore.make(databaseURL: url, role: .guest)
        try await KeepTalkingContext(id: UUID()).save(on: guest.database)
        let folder = URL(filePath: url.path + KeepTalkingMutationMailbox.suffix)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
        let owner = try await KeepTalkingModelStore.make(databaseURL: url, role: .owner)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        let start = owner.rowLog.missed(in: [KeepTalkingNode.schema], since: nil).cursor
        try Data("nonsense".utf8).write(to: folder.appending(path: "x.json"))
        #expect(owner.rowLog.missed(in: [KeepTalkingNode.schema], since: start).changes[KeepTalkingNode.self] == .all)
    }

    @Test("rows written as raw SQL reach the signals once registered")
    func registeredByHand() async throws {
        let fixture = try await Fixture()
        let start = fixture.app.rowLog.missed(in: [KeepTalkingContext.schema], since: nil).cursor
        fixture.app.rowLog.register(.rows([fixture.contextID], of: KeepTalkingContext.self))
        let missed = fixture.app.rowLog.missed(in: [KeepTalkingContext.schema], since: start).changes
        #expect(missed[KeepTalkingContext.self] == .rows([fixture.contextID]))
        #expect(fixture.posted.isEmpty)
    }
}
