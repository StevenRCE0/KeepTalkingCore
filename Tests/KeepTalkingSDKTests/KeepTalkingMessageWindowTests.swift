import FluentKit
import Foundation
import Observation
import Testing

@testable import KeepTalkingSDK

struct KeepTalkingMessageWindowTests {
    private struct Fixture {
        let store: KeepTalkingInMemoryStore
        let stored: KeepTalkingStoredSignals
        let context: KeepTalkingContext
        var rows: [KeepTalkingContextMessage] = []

        var contextID: UUID { context.id! }

        init(messages count: Int) async throws {
            store = try await KeepTalkingInMemoryStore.make()
            stored = KeepTalkingStoredSignals(store: store)
            context = KeepTalkingContext(id: UUID())
            try await context.save(on: store.database)
            for index in 0..<count { rows.append(try await add("m\(index)", at: Double(index))) }
        }

        @discardableResult
        func add(_ content: String, at timestamp: Double, in other: KeepTalkingContext? = nil) async throws
            -> KeepTalkingContextMessage
        {
            let row = KeepTalkingContextMessage(
                id: UUID(), context: other ?? context, sender: .node(node: UUID()), content: content,
                timestamp: Date(timeIntervalSince1970: timestamp))
            try await row.save(on: store.database)
            return row
        }

        func key(_ row: KeepTalkingContextMessage) async throws -> KeepTalkingMessageKey {
            try #require(
                try await KeepTalkingMessagingActuator.messageKeys(for: [row.id!], in: contextID)(store.database)[
                    row.id!])
        }
    }

    private static func contents(_ window: KeepTalkingMessageWindow) -> [String] {
        window.messages.current.map(\.content)
    }

    @Test("the range starts empty, and the latest rows move it to the end")
    func latest() async throws {
        let fixture = try await Fixture(messages: 10)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4)
        try await window.messages.caughtUp()
        #expect(window.position.current == .init())
        #expect(window.messages.current.isEmpty)

        try await window.show(.latest)
        #expect(Self.contents(window) == ["m6", "m7", "m8", "m9"])
        let lower = KeepTalkingMessageBound.before(try await fixture.key(fixture.rows[6]))
        #expect(
            window.position.current
                == .init(focus: .latest, range: .init(lower: lower, upper: .end), hasOlder: true, hasNewer: false))
        #expect(window.key(for: fixture.rows[7].id!) == (try await fixture.key(fixture.rows[7])))

        let version = window.messages.version
        try await window.show(.latest)
        #expect(window.messages.version == version)
    }

    @Test("a short conversation is all inside the range, and the oldest rows start from the top")
    func shortAndOldest() async throws {
        let fixture = try await Fixture(messages: 3)
        let whole = fixture.stored.messages(in: fixture.contextID, pageSize: 10)
        try await whole.show(.latest)
        #expect(whole.position.current == .init(focus: .latest, range: .all))

        let top = fixture.stored.messages(in: fixture.contextID, pageSize: 2)
        try await top.show(.oldest)
        #expect(Self.contents(top) == ["m0", "m1"])
        #expect(top.position.current.hasNewer && !top.position.current.hasOlder)
        try await top.show(.around(fixture.rows[1].id!))
        #expect(Self.contents(top) == ["m0", "m1", "m2"])
        #expect(top.position.current.range == .all)
    }

    @Test("writes reach the rows inside the range and no others")
    func followsWritesInsideTheRange() async throws {
        var fixture = try await Fixture(messages: 10)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4)
        try await window.show(.latest)
        let untouched = try #require(window.messages[fixture.rows[7].id!])
        let woken = SignalRecorder<String>()
        withObservationTracking {
            _ = window.messages[fixture.rows[7].id!]
        } onChange: {
            woken.record("m7")
        }
        withObservationTracking {
            _ = window.messages[fixture.rows[8].id!]
        } onChange: {
            woken.record("m8")
        }

        fixture.rows.append(try await fixture.add("tail", at: 20))
        try await fixture.add("before the range", at: 2.5)
        try await fixture.add("inside", at: 7.5)
        let other = KeepTalkingContext(id: UUID())
        try await other.save(on: fixture.store.database)
        try await fixture.add("elsewhere", at: 8.5, in: other)
        fixture.rows[8].content = "edited"
        try await fixture.rows[8].save(on: fixture.store.database)
        fixture.rows[1].content = "edited outside"
        try await fixture.rows[1].save(on: fixture.store.database)
        try await window.messages.caughtUp()

        #expect(Self.contents(window) == ["m6", "m7", "inside", "edited", "m9", "tail"])
        #expect(window.messages[fixture.rows[7].id!] === untouched)
        #expect(woken.snapshot == ["m8"])

        try await fixture.rows[9].delete(on: fixture.store.database)
        try await window.messages.caughtUp()
        #expect(Self.contents(window) == ["m6", "m7", "inside", "edited", "tail"])
    }

    @Test("moving the focus reads only what is missing, and lands as one batch")
    func aroundARow() async throws {
        let fixture = try await Fixture(messages: 20)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4, maxLoaded: 9)
        try await window.show(.latest)
        let batches = SignalRecorder<[UUID: KeepTalkingContextMessage?]>()
        window.messages.observe(batches.record)
        await batches.waitForCount(1)

        try await window.show(.around(fixture.rows[17].id!))
        #expect(Self.contents(window) == ["m13", "m14", "m15", "m16", "m17", "m18", "m19"])
        #expect(window.position.current.hasOlder && !window.position.current.hasNewer)
        await batches.waitForCount(2)
        #expect(Set(batches.snapshot[1].keys) == Set(fixture.rows[13...15].map { $0.id! }))

        try await window.show(.around(fixture.rows[13].id!))
        #expect(Self.contents(window) == (9...17).map { "m\($0)" })
        #expect(window.position.current.hasOlder && window.position.current.hasNewer)
        #expect(
            window.position.current.range
                == .init(
                    lower: .before(try await fixture.key(fixture.rows[9])),
                    upper: .after(try await fixture.key(fixture.rows[17]))))
        await batches.waitForCount(3)
        await batches.settle()
        #expect(batches.snapshot.count == 3)
        #expect(batches.snapshot[2][fixture.rows[19].id!] == .some(nil))

        try await fixture.add("past the newer edge", at: 30)
        try await window.messages.caughtUp()
        #expect(Self.contents(window).last == "m17")

        try await window.show(.around(fixture.rows[1].id!))
        #expect(Self.contents(window) == ["m0", "m1", "m2", "m3", "m4"])
        #expect(!window.position.current.hasOlder && window.position.current.hasNewer)
    }

    @Test("the latest rows join the ones held when a page reaches them, and replace them when it doesn't")
    func backToLatest() async throws {
        let fixture = try await Fixture(messages: 30)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 5, maxLoaded: 12)
        try await window.show(.latest)
        try await window.show(.around(fixture.rows[18].id!))
        #expect(Self.contents(window).last == "m23" || Self.contents(window).last == "m22")
        #expect(window.position.current.hasNewer)

        try await window.show(.latest)
        #expect(Self.contents(window) == (25...29).map { "m\($0)" })
        #expect(window.position.current.hasOlder && !window.position.current.hasNewer)

        try await window.show(.around(fixture.rows[21].id!))
        try await window.show(.latest)
        #expect(Self.contents(window) == (18...29).map { "m\($0)" })
        #expect(window.position.current.range.upper == .end)
    }

    @Test("a thread's window keeps to its scope")
    func scopeBoundsTheWindow() async throws {
        let fixture = try await Fixture(messages: 10)
        let scope = KeepTalkingMessageRange.thread(
            start: try await fixture.key(fixture.rows[2]), end: try await fixture.key(fixture.rows[5]))
        let window = fixture.stored.messages(in: fixture.contextID, scope: scope, pageSize: 10)
        try await window.show(.oldest)
        #expect(Self.contents(window) == ["m2", "m3", "m4", "m5"])
        #expect(window.position.current.range == scope)
        try await window.show(.around(fixture.rows[8].id!))
        #expect(Self.contents(window) == ["m2", "m3", "m4", "m5"])

        try await fixture.add("after the thread", at: 6.5)
        try await fixture.add("in the thread", at: 3.5)
        try await window.messages.caughtUp()
        #expect(Self.contents(window) == ["m2", "m3", "in the thread", "m4", "m5"])
    }

    @Test("asking for the same rows from several places reads them once, and a row written meanwhile is not lost")
    func requestsAreShared() async throws {
        let fixture = try await Fixture(messages: 9)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 3)
        async let first: Void = window.show(.latest)
        async let second: Void = window.show(.latest)
        try await fixture.add("late", at: 50)
        _ = try await (first, second)
        try await window.messages.caughtUp()
        #expect(Self.contents(window).suffix(2) == ["m8", "late"])
        #expect(window.messages.version <= 2)

        let version = window.messages.version
        let row = fixture.rows[7].id!
        async let third: Void = window.show(.around(row))
        async let fourth: Void = window.show(.around(row))
        _ = try await (third, fourth)
        #expect(Self.contents(window) == ["m4", "m5", "m6", "m7", "m8", "late"])
        #expect(window.messages.version == version + 1)
    }

    @Test("a file's record follows its row while an attachment in the window points at it")
    func blobRecordsFollow() async throws {
        let fixture = try await Fixture(messages: 3)
        let attachment = KeepTalkingContextAttachment(
            context: fixture.context, parentMessageID: fixture.rows[2].id, sender: .node(node: UUID()),
            blobID: "blob-1",
            filename: "a.txt", mimeType: "text/plain", byteCount: 10, sortIndex: 0)
        try await attachment.save(on: fixture.store.database)
        let record = KeepTalkingBlobRecord(
            blobID: "blob-1", availability: .partial, mimeType: "text/plain", byteCount: 10, receivedBytes: 0)
        try await record.save(on: fixture.store.database)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 10)
        try await window.show(.latest)
        #expect(window.blobRecords["blob-1"]?.availability == .partial)
        #expect(window.messages[fixture.rows[2].id!]?.attachments.map(\.blobID) == ["blob-1"])

        record.availability = .ready
        record.receivedBytes = 10
        try await record.save(on: fixture.store.database)
        try await window.messages.caughtUp()
        #expect(window.blobRecords["blob-1"]?.availability == .ready)

        // A blob update in the same batch as a message write (even in another context) is not dropped.
        let other = KeepTalkingContext(id: UUID())
        try await other.save(on: fixture.store.database)
        try await fixture.add("elsewhere", at: 50, in: other)
        record.availability = .missing
        try await record.save(on: fixture.store.database)
        try await window.messages.caughtUp()
        #expect(window.blobRecords["blob-1"]?.availability == .missing)

        // Removing the message cleans up its unreferenced blob record.
        try await fixture.rows[2].delete(on: fixture.store.database)
        try await window.messages.caughtUp()
        #expect(window.blobRecords["blob-1"] == nil)
    }

    @Test("older rows still load after every held row is deleted")
    func recoversWhenHeldRowsAreDeleted() async throws {
        let fixture = try await Fixture(messages: 8)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 3)
        try await window.show(.latest)
        for row in fixture.rows[5...7] { try await row.delete(on: fixture.store.database) }
        try await window.messages.caughtUp()
        #expect(window.messages.current.isEmpty)
        #expect(window.position.current.hasOlder)

        try await window.show(.around(fixture.rows[4].id!))
        #expect(Self.contents(window) == ["m1", "m2", "m3", "m4"])
        #expect(window.position.current.hasOlder && !window.position.current.hasNewer)
    }
}
