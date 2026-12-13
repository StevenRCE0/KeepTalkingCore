import Foundation

/// Attachment blobs a client is pulling: one holder at a time per blob, asked
/// for a window of chunks at a time, and a quiet period between `wanted`
/// announcements of the same blob.
///
/// Chunks can arrive out of order (a bulk frame rides a stream of its own on a
/// peer link), so one ahead of the partial file waits here until the gap
/// fills: the partial file only ever grows at its end, which keeps a pull
/// resumable from its size.
actor KeepTalkingBlobPullTracker {
    struct Window: Equatable, Sendable {
        let offset: Int
        let count: Int
    }

    struct Receipt: Sendable {
        let offer: KeepTalkingBlobTransferEnvelope.Offered
        let previous: Int
        let received: Int
        let next: Window?

        var isComplete: Bool { received >= offer.byteCount }
    }

    enum Stall: Equatable, Sendable {
        case moving
        case retry(Window)
        case gaveUp
    }

    private struct Pull {
        let holder: UUID
        let offer: KeepTalkingBlobTransferEnvelope.Offered
        var received: Int
        var requested: Int
        var checked: Int
        var stalls = 0
        var ahead: [Int: Data] = [:]
    }

    static let wantedInterval: TimeInterval = 10
    static let chunkSize = 128 * 1024
    static let window = 4
    static let maxStalls = 5

    private var pulls: [String: Pull] = [:]
    private var lastWanted: [String: Date] = [:]

    /// The blobs worth announcing as wanted now: not being pulled, and not
    /// announced within `wantedInterval`. Marks them announced.
    func dueForAnnouncement(_ blobIDs: [String], now: Date = Date()) -> [String] {
        var due: [String] = []
        for blobID in Set(blobIDs).sorted() {
            if pulls[blobID] != nil { continue }
            if let last = lastWanted[blobID], now.timeIntervalSince(last) < Self.wantedInterval { continue }
            lastWanted[blobID] = now
            due.append(blobID)
        }
        return due
    }

    /// Starts pulling `blobID` from `holder`, `offset` bytes of it already in
    /// the partial file, and returns the first window to ask for. Nil while
    /// another pull of it is live, or when there's nothing left to ask for.
    func begin(
        _ blobID: String,
        offer: KeepTalkingBlobTransferEnvelope.Offered,
        from holder: UUID,
        offset: Int
    ) -> Window? {
        guard pulls[blobID] == nil, offset < offer.byteCount else { return nil }
        var pull = Pull(holder: holder, offer: offer, received: offset, requested: offset, checked: offset)
        let window = Self.next(&pull)
        pulls[blobID] = pull

        return window
    }

    /// Whether `blobID` is being pulled from `holder`.
    func isPulling(_ blobID: String, from holder: UUID) -> Bool {
        pulls[blobID]?.holder == holder
    }

    /// Takes the chunk at `offset` from `holder`, hands `append` whatever now
    /// continues the partial file, in order, and says what to ask for next.
    /// Nil when the chunk was refused or only held back. A failed append ends
    /// the pull.
    func receive(
        _ blobID: String,
        offset: Int,
        data: Data,
        from holder: UUID,
        append: @Sendable (Data) throws -> Void
    ) throws -> Receipt? {
        guard var pull = pulls[blobID], pull.holder == holder, offset >= pull.received, !data.isEmpty,
            data.count <= Self.chunkSize, offset + data.count <= pull.offer.byteCount
        else { return nil }
        guard offset == pull.received else {
            guard offset < pull.received + 2 * Self.window * Self.chunkSize else { return nil }
            pull.ahead[offset] = data
            pulls[blobID] = pull
            return nil
        }
        let previous = pull.received
        var next: Data? = data
        do {
            while let chunk = next {
                try append(chunk)
                pull.received += chunk.count
                next = pull.ahead.removeValue(forKey: pull.received)
            }
        } catch {
            pulls[blobID] = nil
            throw error
        }
        pull.ahead = pull.ahead.filter { $0.key > pull.received }
        guard pull.received < pull.offer.byteCount else {
            pulls[blobID] = nil
            lastWanted[blobID] = nil
            return Receipt(offer: pull.offer, previous: previous, received: pull.received, next: nil)
        }
        let window = Self.next(&pull)
        pulls[blobID] = pull

        return Receipt(offer: pull.offer, previous: previous, received: pull.received, next: window)
    }

    /// Called every so often while `blobID` is pulled: a window to ask for
    /// again from the end of the partial file when nothing arrived since the
    /// last check, until `maxStalls` checks in a row end the pull.
    func checkStall(_ blobID: String, from holder: UUID) -> Stall? {
        guard var pull = pulls[blobID], pull.holder == holder else { return nil }
        if pull.received > pull.checked {
            pull.checked = pull.received
            pull.stalls = 0
            pulls[blobID] = pull
            return .moving
        }
        pull.stalls += 1
        guard pull.stalls <= Self.maxStalls else {
            finish(blobID)
            return .gaveUp
        }
        let count = min(Self.window, Self.chunks(pull.offer.byteCount - pull.received))
        pull.requested = max(pull.requested, min(pull.received + count * Self.chunkSize, pull.offer.byteCount))
        pulls[blobID] = pull

        return .retry(Window(offset: pull.received, count: count))
    }

    /// The pull ended, done or not. The next `wanted` may go out at once.
    func finish(_ blobID: String) {
        pulls[blobID] = nil
        lastWanted[blobID] = nil
    }

    private static func next(_ pull: inout Pull) -> Window? {
        pull.requested = max(pull.requested, pull.received)
        let outstanding = chunks(pull.requested - pull.received)
        guard pull.requested < pull.offer.byteCount, outstanding * 2 <= window else { return nil }
        let window = Window(
            offset: pull.requested,
            count: min(window - outstanding, chunks(pull.offer.byteCount - pull.requested))
        )
        pull.requested = min(pull.requested + window.count * chunkSize, pull.offer.byteCount)

        return window
    }

    private static func chunks(_ bytes: Int) -> Int {
        bytes <= 0 ? 0 : (bytes + chunkSize - 1) / chunkSize
    }
}
