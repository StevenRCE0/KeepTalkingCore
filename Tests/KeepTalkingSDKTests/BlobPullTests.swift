import Crypto
import Foundation
import Testing

@testable import KeepTalkingSDK

/// The bookkeeping behind pull-only blobs: the one pull core both kinds share
/// (one holder per pull, windows, gaps, backoff, giving up), spaced
/// announcements, and the one-time-blob outbox and assembler.
struct BlobPullTests {
    private typealias Pulls = KeepTalkingAttachmentPulls

    private static func offer(_ byteCount: Int) -> KeepTalkingBlobTransferEnvelope.Offered {
        .init(item: .attachment(blobID: "b"), byteCount: byteCount)
    }

    @Test("A blob is pulled from one holder, a window at a time, chunks held back until they continue the file")
    func pullWindows() async throws {
        let pulls = Pulls()
        let alice = UUID()
        let bob = UUID()
        let chunk = { (index: Int) in Data(repeating: UInt8(index), count: index == 5 ? 10 : 8) }
        let appended = Appended()
        let deliver: @Sendable (Int, Data) throws -> Void = { _, data in appended.add(data) }
        let start = Date()
        let offer = Self.offer(5 * Pulls.chunkSize + 10)

        #expect(await pulls.begin("b", info: offer, from: alice, total: 6, now: start) == .init(first: 0, count: 4))
        #expect(await pulls.begin("b", info: offer, from: bob, total: 6) == nil)
        #expect(await pulls.isPulling("b", from: alice))
        #expect(await !pulls.isPulling("b", from: bob))
        #expect(await pulls.info("b", from: alice) == offer)

        #expect(
            try await pulls.receive("b", index: 1, data: chunk(1), from: alice, now: start, deliver: deliver) == nil)
        #expect(try await pulls.receive("b", index: 0, data: chunk(0), from: bob, now: start, deliver: deliver) == nil)
        let first = try #require(
            try await pulls.receive("b", index: 0, data: chunk(0), from: alice, now: start, deliver: deliver))
        #expect(first.previous == 0)
        #expect(first.received == 2)
        #expect(first.next == .init(first: 4, count: 2))
        #expect(appended.values == [chunk(0), chunk(1)])

        #expect(await pulls.checkStall("b", from: alice, now: start.addingTimeInterval(2)) == .moving)
        #expect(
            await pulls.checkStall("b", from: alice, now: start.addingTimeInterval(4))
                == .retry(.init(first: 2, count: 1)))
        for index in 2...4 {
            _ = try await pulls.receive(
                "b", index: index, data: chunk(index), from: alice, now: start, deliver: deliver)
        }
        let last = try #require(
            try await pulls.receive("b", index: 5, data: chunk(5), from: alice, now: start, deliver: deliver))
        #expect(last.isComplete)
        #expect(last.info == offer)
        #expect(await !pulls.isPulling("b", from: alice))
        #expect(appended.values == (0...5).map(chunk))
        #expect(await pulls.stats.discardedChunks == 1)
    }

    @Test("A pull resumes after the chunks already stored")
    func pullResumes() async {
        let pulls = KeepTalkingOneTimeBlobPulls()
        let id = UUID()
        #expect(await pulls.begin(id, info: (), from: UUID(), total: 6, received: 4) == .init(first: 4, count: 2))
        #expect(await pulls.begin(UUID(), info: (), from: UUID(), total: 3, received: 3) == nil)
    }

    @Test("A quiet pull asks for its one missing chunk with backoff, then gives up and marks the holder")
    func pullGivesUp() async {
        let pulls = Pulls()
        let alice = UUID()
        let window = Pulls.Window(first: 0, count: 1)
        let start = Date()
        func check(_ seconds: TimeInterval) async -> Pulls.Stall? {
            await pulls.checkStall("b", from: alice, now: start.addingTimeInterval(seconds))
        }

        #expect(await pulls.begin("b", info: Self.offer(10), from: alice, total: 1, now: start) == window)
        #expect(await check(2) == .moving)
        #expect(await check(4) == .retry(window))
        #expect(await check(10) == .moving)
        #expect(await check(12) == .retry(window))
        #expect(await check(26) == .moving)
        #expect(await check(28) == .retry(window))
        #expect(await check(30) == .gaveUp)
        #expect(await check(32) == nil)
        #expect(await pulls.recentlyStalled("b", on: alice, now: start.addingTimeInterval(31)))
        #expect(await !pulls.recentlyStalled("b", on: UUID(), now: start.addingTimeInterval(31)))
        #expect(await !pulls.recentlyStalled("b", on: alice, now: start.addingTimeInterval(200)))
        #expect(await pulls.begin("b", info: Self.offer(10), from: UUID(), total: 1) == window)
        let stats = await pulls.stats
        #expect(stats.retries == 3)
        #expect(stats.gaveUp == 1)
        #expect(stats.started == 2)
    }

    @Test("A chunk past a gap means the gap was lost: it is asked for again soon, and arrivals keep the pull alive")
    func pullRetriesLostGap() async throws {
        let pulls = Pulls()
        let alice = UUID()
        let deliver: @Sendable (Int, Data) throws -> Void = { _, _ in }
        let start = Date()
        func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

        _ = await pulls.begin("b", info: Self.offer(8 * Pulls.chunkSize), from: alice, total: 8, now: start)
        _ = try await pulls.receive("b", index: 1, data: Data([1]), from: alice, now: at(1), deliver: deliver)
        #expect(await pulls.checkStall("b", from: alice, now: at(2)) == .moving)
        #expect(await pulls.checkStall("b", from: alice, now: at(3)) == .retry(.init(first: 0, count: 1)))
        _ = try await pulls.receive("b", index: 2, data: Data([2]), from: alice, now: at(20), deliver: deliver)
        #expect(await pulls.checkStall("b", from: alice, now: at(45)) == .retry(.init(first: 0, count: 1)))
        #expect(await pulls.checkStall("b", from: alice, now: at(49)) != .gaveUp)
        let receipt = try #require(
            try await pulls.receive("b", index: 0, data: Data([0]), from: alice, now: at(50), deliver: deliver))
        #expect(receipt.received == 3)
    }

    @Test("A 2 MB blob completes over a 40 KB/s link that loses every fifth chunk, without giving up")
    func slowLossyLinkCompletes() async throws {
        let pulls = KeepTalkingOneTimeBlobPulls()
        let id = UUID()
        let holder = UUID()
        let chunkCount = 16
        let appended = Appended()
        let deliver: @Sendable (Int, Data) throws -> Void = { _, data in appended.add(data) }
        let start = Date()
        let secondsPerChunk = Double(128 * 1024) * 4 / 3 / (40 * 1024)

        var now: TimeInterval = 0
        var linkFree: TimeInterval = 0
        var sent = 0
        var inFlight: [(index: Int, at: TimeInterval)] = []
        func send(_ window: KeepTalkingOneTimeBlobPulls.Window?) {
            guard let window else { return }
            for index in window.first..<(window.first + window.count) {
                sent += 1
                linkFree = max(linkFree, now) + secondsPerChunk
                guard sent % 5 != 0 else { continue }
                inFlight.append((index, linkFree + 0.3))
            }
        }

        send(await pulls.begin(id, info: (), from: holder, total: chunkCount, now: start))
        var complete = false
        var nextCheck: TimeInterval = 2
        while !complete, now < 3600 {
            now += 0.25
            let due = inFlight.filter { $0.at <= now }
            inFlight.removeAll { $0.at <= now }
            for chunk in due {
                guard
                    let receipt = try await pulls.receive(
                        id, index: chunk.index, data: Data([UInt8(chunk.index)]), from: holder,
                        now: start.addingTimeInterval(now), deliver: deliver)
                else { continue }
                if receipt.isComplete { complete = true }
                send(receipt.next)
            }
            if now >= nextCheck {
                nextCheck += 2
                switch await pulls.checkStall(id, from: holder, now: start.addingTimeInterval(now)) {
                    case .retry(let window)?: send(window)
                    case .gaveUp?: Issue.record("gave up at \(now)s")
                    default: break
                }
            }
        }

        #expect(complete)
        #expect(appended.values == (0..<chunkCount).map { Data([UInt8($0)]) })
        #expect(sent <= chunkCount * 2, "sent \(sent) chunks for \(chunkCount)")
        #expect(now < Double(chunkCount) * secondsPerChunk * 2.5, "took \(now)s")
        #expect(await pulls.stats.gaveUp == 0)
    }

    @Test("A wanted blob is announced once per interval in each conversation, and not while it's being pulled")
    func announcements() async {
        let pulls = Pulls()
        let start = Date()
        let conversation = UUID()
        let direct = UUID()
        #expect(await pulls.dueForAnnouncement(["a", "b", "a"], in: conversation, now: start) == ["a", "b"])
        #expect(await pulls.dueForAnnouncement(["a"], in: conversation, now: start.addingTimeInterval(5)) == [])
        #expect(await pulls.dueForAnnouncement(["a"], in: direct, now: start.addingTimeInterval(5)) == ["a"])
        await pulls.forgetAnnouncements(in: direct)
        #expect(await pulls.dueForAnnouncement(["a"], in: direct, now: start.addingTimeInterval(7)) == ["a"])
        #expect(await pulls.dueForAnnouncement(["a"], in: conversation, now: start.addingTimeInterval(7)) == [])
        _ = await pulls.begin("b", info: Self.offer(10), from: UUID(), total: 1)
        #expect(
            await pulls.dueForAnnouncement(["a", "b"], in: conversation, now: start.addingTimeInterval(11)) == ["a"])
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

    @Test("The assembler stores chunks by index, says how many lead, and keeps them when a pull fails")
    func assemblerStores() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assembler = KeepTalkingOneTimeBlobAssembler(baseDirectory: directory)
        let transferID = UUID()

        #expect(await assembler.prepare(transferID, chunkCount: 6) == 0)
        await assembler.store(transferID, [(0, Data([0])), (1, Data([1])), (3, Data([3]))])
        #expect(await assembler.prepare(transferID, chunkCount: 6) == 2)

        let waiting = Task { try await assembler.awaitCompletion(transferID: transferID) }
        try await Task.sleep(for: .milliseconds(50))
        await assembler.pullFailed(transferID, error: KeepTalkingOneTimeBlobError.transferFailed(transferID, "reset"))
        await #expect(throws: KeepTalkingOneTimeBlobError.self) { try await waiting.value }
        #expect(await assembler.prepare(transferID, chunkCount: 6) == 2)

        await assembler.store(transferID, [(2, Data([2])), (4, Data([4])), (5, Data([5])), (9, Data([9]))])
        try await assembler.awaitCompletion(transferID: transferID)
        #expect(
            try await assembler.orderedCiphertextChunks(transferID: transferID).map(\.data)
                == (0..<6).map { Data([UInt8($0)]) })
        #expect(await assembler.prepare(transferID, chunkCount: 6) == nil)
    }

    @Test("An empty one-time blob completes without a pull")
    func emptyBlobCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assembler = KeepTalkingOneTimeBlobAssembler(baseDirectory: directory)
        let transferID = UUID()

        #expect(await assembler.prepare(transferID, chunkCount: 0) == nil)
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
