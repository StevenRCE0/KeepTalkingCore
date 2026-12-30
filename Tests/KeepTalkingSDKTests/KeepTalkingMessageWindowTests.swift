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

    @Test("the range starts empty, and the first page moves it onto the newest rows")
    func firstPage() async throws {
        let fixture = try await Fixture(messages: 10)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4)
        try await window.messages.caughtUp()
        #expect(window.range.current == .empty)
        #expect(window.messages.current.isEmpty)

        try await window.showFirstPage()
        #expect(Self.contents(window) == ["m6", "m7", "m8", "m9"])
        #expect(window.edges.current == .init(hasOlder: true, hasNewer: false))
        #expect(window.range.current == .init(lower: .before(try await fixture.key(fixture.rows[6])), upper: .end))
        #expect(window.key(for: fixture.rows[7].id!) == (try await fixture.key(fixture.rows[7])))

        let version = window.messages.version
        try await window.showFirstPage()
        #expect(window.messages.version == version)
    }

    @Test("a short conversation is all inside the range, and a window docked at the top starts from the oldest")
    func shortAndTopDocked() async throws {
        let fixture = try await Fixture(messages: 3)
        let whole = fixture.stored.messages(in: fixture.contextID, pageSize: 10)
        try await whole.showFirstPage()
        #expect(whole.range.current == .all)
        #expect(whole.edges.current == .init())

        let top = fixture.stored.messages(in: fixture.contextID, docking: .top, pageSize: 2)
        try await top.showFirstPage()
        #expect(Self.contents(top) == ["m0", "m1"])
        #expect(top.edges.current == .init(hasOlder: false, hasNewer: true))
        try await top.extendAway()
        #expect(Self.contents(top) == ["m0", "m1", "m2"])
        #expect(top.range.current == .all)
    }

    @Test("writes reach the rows inside the range and no others")
    func followsWritesInsideTheRange() async throws {
        var fixture = try await Fixture(messages: 10)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4)
        try await window.showFirstPage()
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

    @Test("extending reads only the next page, and the far edge moves in when the window is full")
    func extendingAndTrimming() async throws {
        let fixture = try await Fixture(messages: 12)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4, maxLoaded: 6)
        try await window.showFirstPage()
        let batches = SignalRecorder<[UUID: KeepTalkingContextMessage?]>()
        window.messages.observe(batches.record)
        await batches.waitForCount(1)

        try await window.extendAway()
        #expect(Self.contents(window) == ["m4", "m5", "m6", "m7", "m8", "m9"])
        #expect(window.edges.current == .init(hasOlder: true, hasNewer: true))
        #expect(
            window.range.current
                == .init(
                    lower: .before(try await fixture.key(fixture.rows[4])),
                    upper: .after(try await fixture.key(fixture.rows[9]))))
        await batches.waitForCount(3)
        #expect(Set(batches.snapshot[1].keys) == Set(fixture.rows[4...7].map { $0.id! }))
        #expect(batches.snapshot[2] == [fixture.rows[10].id!: nil, fixture.rows[11].id!: nil])

        try await fixture.add("past the newer edge", at: 30)
        try await window.messages.caughtUp()
        #expect(Self.contents(window) == ["m4", "m5", "m6", "m7", "m8", "m9"])

        try await window.extend(.newer)
        #expect(Self.contents(window) == ["m7", "m8", "m9", "m10", "m11", "past the newer edge"])
        #expect(window.edges.current == .init(hasOlder: true, hasNewer: false))
        #expect(window.range.current.upper == .end)
    }

    @Test("a thread's window keeps to its scope")
    func scopeBoundsTheWindow() async throws {
        let fixture = try await Fixture(messages: 10)
        let scope = KeepTalkingMessageRange.thread(
            start: try await fixture.key(fixture.rows[2]), end: try await fixture.key(fixture.rows[5]))
        let window = fixture.stored.messages(in: fixture.contextID, scope: scope, docking: .top, pageSize: 10)
        try await window.showFirstPage()
        #expect(Self.contents(window) == ["m2", "m3", "m4", "m5"])
        #expect(window.range.current == scope)

        try await fixture.add("after the thread", at: 6.5)
        try await fixture.add("in the thread", at: 3.5)
        try await window.messages.caughtUp()
        #expect(Self.contents(window) == ["m2", "m3", "in the thread", "m4", "m5"])
    }

    @Test("two callers of the first page share one read, and a row written meanwhile is not lost")
    func firstPageIsShared() async throws {
        let fixture = try await Fixture(messages: 5)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 3)
        async let first: Void = window.showFirstPage()
        async let second: Void = window.showFirstPage()
        try await fixture.add("late", at: 50)
        _ = try await (first, second)
        try await window.messages.caughtUp()

        #expect(Self.contents(window).suffix(2) == ["m4", "late"])
        #expect(window.messages.version <= 2)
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
        try await window.showFirstPage()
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

    @Test("extending still loads older rows after every held row is deleted")
    func extendRecoversWhenHeldRowsAreDeleted() async throws {
        let fixture = try await Fixture(messages: 8)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 3)
        try await window.showFirstPage()
        #expect(Self.contents(window) == ["m5", "m6", "m7"])
        #expect(window.edges.current.hasOlder)

        for row in fixture.rows[5...7] { try await row.delete(on: fixture.store.database) }
        try await window.messages.caughtUp()
        #expect(window.messages.current.isEmpty)

        try await window.extendAway()
        #expect(Self.contents(window) == ["m2", "m3", "m4"])
        #expect(window.edges.current == .init(hasOlder: true, hasNewer: false))
    }

    @Test("concurrent extends in the same direction coalesce into one page")
    func concurrentExtendsCoalesce() async throws {
        let fixture = try await Fixture(messages: 15)
        let window = fixture.stored.messages(in: fixture.contextID, pageSize: 4)
        try await window.showFirstPage()
        #expect(Self.contents(window) == ["m11", "m12", "m13", "m14"])

        async let first: Void = window.extendAway()
        async let second: Void = window.extendAway()
        _ = try await (first, second)

        #expect(Self.contents(window) == ["m7", "m8", "m9", "m10", "m11", "m12", "m13", "m14"])
    }
}
