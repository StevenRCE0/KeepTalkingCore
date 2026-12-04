import Foundation

/// Shares link-preview fetches between everyone asking about the same URL for
/// a few minutes: a composer showing the preview while the message is typed,
/// then the send path attaching it.
///
/// The composer usually asks first, so by the time the message is sent the
/// preview is already here and the send doesn't wait. A request still in
/// flight is joined, not repeated. Each fetch runs detached from whoever
/// started it: a send that gives up at its budget leaves it running for the
/// next asker instead of cancelling it for everyone.
public actor KeepTalkingLinkPreviewCache: KeepTalkingLinkPreviewFetching {
    private struct Entry {
        let startedAt: ContinuousClock.Instant
        let task: Task<KeepTalkingFetchedLinkPreview?, Never>
    }

    private let upstream: any KeepTalkingLinkPreviewFetching
    private let lifetime: Duration
    private let capacity: Int
    private var entries: [URL: Entry] = [:]

    /// - Parameters:
    ///   - lifetime: How long an answer — a miss included — is reused.
    ///   - capacity: Entries kept before the oldest are dropped.
    public init(
        wrapping upstream: any KeepTalkingLinkPreviewFetching,
        lifetime: Duration = .seconds(600),
        capacity: Int = 64
    ) {
        self.upstream = upstream
        self.lifetime = lifetime
        self.capacity = capacity
    }

    public func preview(for url: URL) async -> KeepTalkingFetchedLinkPreview? {
        guard !Task.isCancelled else { return nil }
        let task = fetchTask(for: url)
        return try? await task.valueRespectingCancellation()
    }

    private func fetchTask(for url: URL) -> Task<KeepTalkingFetchedLinkPreview?, Never> {
        let now = ContinuousClock.now
        entries = entries.filter { now - $0.value.startedAt < lifetime }
        if let existing = entries[url] {
            return existing.task
        }

        if entries.count >= capacity,
            let oldest = entries.min(by: { $0.value.startedAt < $1.value.startedAt })?.key
        {
            entries.removeValue(forKey: oldest)
        }
        let upstream = self.upstream
        let task = Task.detached {
            await upstream.preview(for: url)
        }
        entries[url] = Entry(startedAt: now, task: task)
        return task
    }
}
