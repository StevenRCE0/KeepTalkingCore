import Foundation

public struct KeepTalkingBlobPullStats: Sendable, Equatable {
    public var active = 0
    public var started = 0
    public var completed = 0
    public var retries = 0
    public var gaveUp = 0
    public var receivedBytes = 0
    public var discardedChunks = 0

    public init() {}
}

/// Blobs a node is pulling, chunk by chunk, from the holder it asked: an
/// attachment from whichever member offered it, a one-time blob from the
/// device that holds it. One holder at a time per blob, asked for a window of
/// chunks at a time.
///
/// Chunks can arrive out of order (a frame can switch carriers mid-pull), so
/// one past a gap waits here and `receive` hands chunks on strictly in order.
/// Within one carrier frames keep their order, so a chunk past a gap means the
/// one in the gap was lost: it is asked for again soon. Otherwise any arrival
/// counts as progress; a quiet pull asks again for the one chunk it waits on,
/// backing off, and gives up once nothing has arrived for `giveUpAfter`.
actor KeepTalkingBlobPulls<Key: Hashable & Sendable, Info: Sendable> {
    struct Window: Equatable, Sendable {
        let first: Int
        let count: Int
    }

    struct Receipt: Sendable {
        let info: Info
        let previous: Int
        let received: Int
        let total: Int
        let next: Window?

        var isComplete: Bool { received >= total }
    }

    enum Stall: Equatable, Sendable {
        case moving
        case retry(Window)
        case gaveUp
    }

    private struct Pull {
        let holder: UUID
        let info: Info
        let total: Int
        var received: Int
        var requested: Int
        var lastArrival: Date
        var retryDelay: TimeInterval
        var nextRetry: Date
        var gapRetry: Date?
        var ahead: [Int: Data] = [:]
    }

    static var window: Int { 4 }
    static var wantedInterval: TimeInterval { 10 }
    static var firstRetry: TimeInterval { 4 }
    static var gapRetry: TimeInterval { 2 }
    static var longestRetry: TimeInterval { 16 }
    static var giveUpAfter: TimeInterval { 30 }
    static var avoidStalledHolder: TimeInterval { 120 }

    private var pulls: [Key: Pull] = [:]
    private var lastWanted: [Key: [UUID: Date]] = [:]
    private var stalled: [Key: (holder: UUID, until: Date)] = [:]
    private var counters = KeepTalkingBlobPullStats()

    var stats: KeepTalkingBlobPullStats {
        var stats = counters
        stats.active = pulls.count
        return stats
    }

    /// The keys worth announcing as wanted in `contextID` now: not being pulled, and not
    /// announced there within `wantedInterval`. Marks them announced.
    func dueForAnnouncement(_ keys: [Key], in contextID: UUID, now: Date = Date()) -> [Key] {
        var due: [Key] = []
        var seen = Set<Key>()
        for key in keys where seen.insert(key).inserted {
            if pulls[key] != nil { continue }
            if let last = lastWanted[key]?[contextID], now.timeIntervalSince(last) < Self.wantedInterval { continue }
            lastWanted[key, default: [:]][contextID] = now
            due.append(key)
        }
        return due
    }

    func forgetAnnouncements(in contextID: UUID) {
        for key in lastWanted.keys { lastWanted[key]?[contextID] = nil }
    }

    /// Whether `holder` stalled on `key` recently, so an offer from someone
    /// else should get the first chance.
    func recentlyStalled(_ key: Key, on holder: UUID, now: Date = Date()) -> Bool {
        guard let entry = stalled[key] else { return false }
        guard entry.until > now else {
            stalled[key] = nil
            return false
        }
        return entry.holder == holder
    }

    /// Starts pulling `total` chunks of `key` from `holder`, the first
    /// `received` of them already stored, and returns the first window to ask
    /// for. Nil while another pull of it is live, or when nothing is left.
    func begin(
        _ key: Key,
        info: Info,
        from holder: UUID,
        total: Int,
        received: Int = 0,
        now: Date = Date()
    ) -> Window? {
        guard pulls[key] == nil, received < total else { return nil }
        var pull = Pull(
            holder: holder,
            info: info,
            total: total,
            received: max(received, 0),
            requested: max(received, 0),
            lastArrival: now,
            retryDelay: Self.firstRetry,
            nextRetry: now.addingTimeInterval(Self.firstRetry)
        )
        let window = Self.next(&pull)
        pulls[key] = pull
        counters.started += 1

        return window
    }

    func isPulling(_ key: Key, from holder: UUID) -> Bool {
        pulls[key]?.holder == holder
    }

    func info(_ key: Key, from holder: UUID) -> Info? {
        guard let pull = pulls[key], pull.holder == holder else { return nil }

        return pull.info
    }

    /// Takes chunk `index` from `holder` and hands `deliver` every chunk that
    /// now continues the stored prefix, in order. Nil when the chunk was
    /// refused or only held back. A failed delivery ends the pull.
    func receive(
        _ key: Key,
        index: Int,
        data: Data,
        from holder: UUID,
        now: Date = Date(),
        deliver: @Sendable (Int, Data) throws -> Void
    ) throws -> Receipt? {
        guard var pull = pulls[key], pull.holder == holder, index >= pull.received, index < pull.total,
            !data.isEmpty
        else {
            counters.discardedChunks += 1
            return nil
        }
        pull.lastArrival = now
        pull.nextRetry = now.addingTimeInterval(pull.retryDelay)
        guard index == pull.received else {
            guard index < pull.received + 2 * Self.window, pull.ahead[index] == nil else {
                counters.discardedChunks += 1
                pulls[key] = pull
                return nil
            }
            pull.ahead[index] = data
            if pull.gapRetry == nil { pull.gapRetry = now.addingTimeInterval(Self.gapRetry) }
            pulls[key] = pull
            return nil
        }
        let previous = pull.received
        var next: Data? = data
        do {
            while let chunk = next {
                try deliver(pull.received, chunk)
                counters.receivedBytes += chunk.count
                pull.received += 1
                next = pull.ahead.removeValue(forKey: pull.received)
            }
        } catch {
            pulls[key] = nil
            throw error
        }
        pull.ahead = pull.ahead.filter { $0.key > pull.received }
        pull.retryDelay = Self.firstRetry
        pull.nextRetry = now.addingTimeInterval(Self.firstRetry)
        pull.gapRetry = pull.ahead.isEmpty ? nil : now.addingTimeInterval(Self.gapRetry)
        guard pull.received < pull.total else {
            pulls[key] = nil
            lastWanted[key] = nil
            stalled[key] = nil
            counters.completed += 1
            return Receipt(info: pull.info, previous: previous, received: pull.received, total: pull.total, next: nil)
        }
        let window = Self.next(&pull)
        pulls[key] = pull

        return Receipt(info: pull.info, previous: previous, received: pull.received, total: pull.total, next: window)
    }

    /// Called every so often while `key` is pulled; see the type's notes.
    func checkStall(_ key: Key, from holder: UUID, now: Date = Date()) -> Stall? {
        guard var pull = pulls[key], pull.holder == holder else { return nil }
        if now.timeIntervalSince(pull.lastArrival) >= Self.giveUpAfter {
            stalled[key] = (holder, now.addingTimeInterval(Self.avoidStalledHolder))
            counters.gaveUp += 1
            finish(key)
            return .gaveUp
        }
        if let gapRetry = pull.gapRetry, now >= gapRetry {
            pull.gapRetry = now.addingTimeInterval(pull.retryDelay)
        } else {
            guard now >= pull.nextRetry else { return .moving }
            pull.nextRetry = now.addingTimeInterval(pull.retryDelay * 2)
        }
        pull.retryDelay = min(pull.retryDelay * 2, Self.longestRetry)
        pull.requested = max(pull.requested, pull.received + 1)
        pulls[key] = pull
        counters.retries += 1

        return .retry(Window(first: pull.received, count: 1))
    }

    /// The pull ended, done or not. The next `wanted` may go out at once.
    func finish(_ key: Key) {
        pulls[key] = nil
        lastWanted[key] = nil
    }

    private static func next(_ pull: inout Pull) -> Window? {
        pull.requested = max(pull.requested, pull.received)
        let outstanding = pull.requested - pull.received
        guard pull.requested < pull.total, outstanding * 2 <= window else { return nil }
        let window = Window(first: pull.requested, count: min(window - outstanding, pull.total - pull.requested))
        pull.requested += window.count

        return window
    }
}

typealias KeepTalkingAttachmentPulls = KeepTalkingBlobPulls<String, KeepTalkingBlobTransferEnvelope.Offered>
typealias KeepTalkingOneTimeBlobPulls = KeepTalkingBlobPulls<UUID, Void>

extension KeepTalkingAttachmentPulls {
    static var chunkSize: Int { 128 * 1024 }

    static func chunkCount(_ byteCount: Int) -> Int {
        byteCount <= 0 ? 0 : (byteCount + chunkSize - 1) / chunkSize
    }

    static func chunkLength(_ index: Int, of byteCount: Int) -> Int {
        min(chunkSize, byteCount - index * chunkSize)
    }
}
