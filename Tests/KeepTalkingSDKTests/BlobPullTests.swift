import Crypto
import Foundation
import Testing

@testable import KeepTalkingSDK

/// The bookkeeping behind pull-only blobs: one holder per pull, spaced
/// announcements, and the one-time-blob outbox and assembler.
struct BlobPullTests {
    @Test("A blob is pulled from one holder, a window at a time, chunks held back until they continue the file")
    func pullWindows() async throws {
        let tracker = KeepTalkingBlobPullTracker()
        let alice = UUID()
        let bob = UUID()
        let size = KeepTalkingBlobPullTracker.chunkSize
        let offer = KeepTalkingBlobTransferEnvelope.Offered(item: .attachment(blobID: "b"), byteCount: 5 * size + 10)
        let chunk = { (index: Int) in Data(repeating: UInt8(index), count: index == 5 ? 10 : size) }
        let appended = Appended()
        let append: @Sendable (Data) throws -> Void = { appended.add($0) }

        #expect(await tracker.begin("b", offer: offer, from: alice, offset: 0) == .init(offset: 0, count: 4))
        #expect(await tracker.begin("b", offer: offer, from: bob, offset: 0) == nil)
        #expect(await tracker.isPulling("b", from: alice))
        #expect(await !tracker.isPulling("b", from: bob))

        #expect(try await tracker.receive("b", offset: size, data: chunk(1), from: alice, append: append) == nil)
        #expect(try await tracker.receive("b", offset: 0, data: chunk(0), from: bob, append: append) == nil)
        let first = try #require(try await tracker.receive("b", offset: 0, data: chunk(0), from: alice, append: append))
        #expect(first.previous == 0)
        #expect(first.received == 2 * size)
        #expect(first.next == .init(offset: 4 * size, count: 2))
        #expect(appended.values == [chunk(0), chunk(1)])

        #expect(await tracker.checkStall("b", from: alice) == .moving)
        #expect(await tracker.checkStall("b", from: alice) == .retry(.init(offset: 2 * size, count: 4)))
        for index in 2...4 {
            _ = try await tracker.receive("b", offset: index * size, data: chunk(index), from: alice, append: append)
        }
        let last = try #require(
            try await tracker.receive("b", offset: 5 * size, data: chunk(5), from: alice, append: append))
        #expect(last.isComplete)
        #expect(await !tracker.isPulling("b", from: alice))
        #expect(appended.values == (0...5).map(chunk))
    }

    @Test("A pull that makes no progress asks again, then gives up so another holder can be tried")
    func pullGivesUp() async {
        let tracker = KeepTalkingBlobPullTracker()
        let alice = UUID()
        let offer = KeepTalkingBlobTransferEnvelope.Offered(item: .attachment(blobID: "b"), byteCount: 10)
        let window = KeepTalkingBlobPullTracker.Window(offset: 0, count: 1)

        #expect(await tracker.begin("b", offer: offer, from: alice, offset: 0) == window)
        for _ in 0..<KeepTalkingBlobPullTracker.maxStalls {
            #expect(await tracker.checkStall("b", from: alice) == .retry(window))
        }
        #expect(await tracker.checkStall("b", from: alice) == .gaveUp)
        #expect(await tracker.checkStall("b", from: alice) == nil)
        #expect(await tracker.begin("b", offer: offer, from: UUID(), offset: 0) == window)
    }

    @Test("A wanted blob is announced once per interval, and not while it's being pulled")
    func announcements() async {
        let tracker = KeepTalkingBlobPullTracker()
        let start = Date()
        let offer = KeepTalkingBlobTransferEnvelope.Offered(item: .attachment(blobID: "b"), byteCount: 10)
        #expect(await tracker.dueForAnnouncement(["a", "b", "a"], now: start) == ["a", "b"])
        #expect(await tracker.dueForAnnouncement(["a"], now: start.addingTimeInterval(5)) == [])
        _ = await tracker.begin("b", offer: offer, from: UUID(), offset: 0)
        #expect(await tracker.dueForAnnouncement(["a", "b"], now: start.addingTimeInterval(11)) == ["a"])
    }

    @Test("The outbox snapshots the file and serves it only to its recipient until it expires")
    func outbox() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = KeepTalkingOneTimeBlobOutbox(directory: directory.appendingPathComponent("outbox"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("source.txt")
        try Data("hello".utf8).write(to: source)

        let recipient = UUID()
        let start = Date()
        let (transferID, byteCount) = try await outbox.hold(
            fileURL: source, key: SymmetricKey(size: .bits256), recipient: recipient, mimeType: "text/plain", now: start
        )
        #expect(byteCount == 5)
        // The producer deleting its file doesn't matter: the outbox holds a copy.
        try FileManager.default.removeItem(at: source)

        #expect(await outbox.entry(for: transferID, requester: UUID(), now: start) == nil)
        let entry = try #require(await outbox.entry(for: transferID, requester: recipient, now: start))
        #expect(try Data(contentsOf: entry.fileURL) == Data("hello".utf8))

        await outbox.sweep(now: start.addingTimeInterval(KeepTalkingOneTimeBlobOutbox.lifetime + 1))
        #expect(await outbox.entry(for: transferID, requester: recipient) == nil)
        #expect(!FileManager.default.fileExists(atPath: entry.fileURL.path))
    }

    @Test("The assembler pulls in windows, one pull per transfer, and a broken pull can be retried")
    func assemblerPulls() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assembler = KeepTalkingOneTimeBlobAssembler(baseDirectory: directory)
        let transferID = UUID()
        let holder = UUID()
        let first = KeepTalkingOneTimeBlobWindow(fromChunk: 0, count: 4)

        #expect(await assembler.beginPull(transferID, from: holder, chunkCount: 6, window: 4) == first)
        #expect(await assembler.beginPull(transferID, from: holder, chunkCount: 6, window: 4) == nil)
        #expect(await assembler.isPulling(transferID, from: holder))
        await assembler.appendChunk(transferID: transferID, chunkIndex: 0, payload: Data([0]), from: UUID())
        #expect(await assembler.receivedCount(transferID, from: holder) == 0)
        await assembler.appendChunk(transferID: transferID, chunkIndex: 0, payload: Data([0]), from: holder)

        await assembler.pullFailed(transferID, error: KeepTalkingOneTimeBlobError.transferFailed(transferID, "reset"))
        #expect(await assembler.beginPull(transferID, from: holder, chunkCount: 6, window: 4) == first)
        #expect(
            await assembler.appendChunk(transferID: transferID, chunkIndex: 0, payload: Data([0]), from: holder) == nil)
        #expect(
            await assembler.appendChunk(transferID: transferID, chunkIndex: 1, payload: Data([1]), from: holder)
                == KeepTalkingOneTimeBlobWindow(fromChunk: 4, count: 2))
        #expect(
            await assembler.resumeWindow(transferID, from: holder)
                == KeepTalkingOneTimeBlobWindow(fromChunk: 2, count: 4))
        for index in 2..<6 {
            #expect(
                await assembler.appendChunk(
                    transferID: transferID, chunkIndex: index, payload: Data([UInt8(index)]), from: holder)
                    == nil)
        }
        #expect(await assembler.receivedCount(transferID, from: holder) == nil)

        try await assembler.awaitCompletion(transferID: transferID)
        #expect(
            try await assembler.orderedCiphertextChunks(transferID: transferID).map(\.data)
                == (0..<6).map { Data([UInt8($0)]) })
        #expect(await assembler.beginPull(transferID, from: holder, chunkCount: 6, window: 4) == nil)
    }

    @Test("An empty one-time blob completes without a pull")
    func emptyBlobCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assembler = KeepTalkingOneTimeBlobAssembler(baseDirectory: directory)
        let transferID = UUID()

        #expect(await assembler.beginPull(transferID, from: UUID(), chunkCount: 0, window: 4) == nil)
        try await assembler.awaitCompletion(transferID: transferID)
        #expect(try await assembler.orderedCiphertextChunks(transferID: transferID).isEmpty)
    }
}

private final class Appended: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Data] = []

    var values: [Data] { lock.withLock { stored } }

    func add(_ data: Data) {
        lock.withLock { stored.append(data) }
    }
}
