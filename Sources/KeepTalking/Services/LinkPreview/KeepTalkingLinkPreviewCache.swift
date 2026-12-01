import Foundation
import NIOConcurrencyHelpers

/// Shares link-preview fetches between everyone asking about the same URL for
/// a few minutes: a composer showing the preview while the message is typed,
/// then the send path attaching it.
///
/// The composer usually asks first, so by the time the message is sent the
/// preview is already here and the send doesn't wait. A request still in
/// flight is joined, not repeated. Each fetch runs detached from whoever
/// started it: a send that gives up at its budget leaves it running for the
/// next asker instead of cancelling it for everyone.
public final class KeepTalkingLinkPreviewCache: KeepTalkingLinkPreviewFetching {
    private final class Entry: Sendable {
        private enum State: Sendable {
            case pending([UUID: CheckedContinuation<KeepTalkingFetchedLinkPreview?, Never>])
            case finished(KeepTalkingFetchedLinkPreview?)
        }

        let startedAt: ContinuousClock.Instant
        private let state = NIOLockedValueBox<State>(.pending([:]))

        init(startedAt: ContinuousClock.Instant) {
            self.startedAt = startedAt
        }

        func complete(with preview: KeepTalkingFetchedLinkPreview?) {
            let waiters = state.withLockedValue {
                state -> [CheckedContinuation<KeepTalkingFetchedLinkPreview?, Never>] in
                guard case .pending(let map) = state else { return [] }
                state = .finished(preview)
                return Array(map.values)
            }
            for continuation in waiters {
                continuation.resume(returning: preview)
            }
        }

        func cancelWaiter(id: UUID) {
            let continuation = state.withLockedValue {
                state -> CheckedContinuation<KeepTalkingFetchedLinkPreview?, Never>? in
                guard case .pending(var map) = state else { return nil }
                let removed = map.removeValue(forKey: id)
                state = .pending(map)
                return removed
            }
            continuation?.resume(returning: nil)
        }

        func wait() async -> KeepTalkingFetchedLinkPreview? {
            if Task.isCancelled {
                return nil
            }
            if let completed = state.withLockedValue({
                state -> KeepTalkingFetchedLinkPreview?? in
                guard case .finished(let preview) = state else { return nil }
                return .some(preview)
            }) {
                return completed
            }

            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    enum Registration {
                        case immediate(KeepTalkingFetchedLinkPreview?)
                        case cancelled
                        case registered
                    }
                    let registration = state.withLockedValue { state -> Registration in
                        switch state {
                            case .finished(let preview):
                                return .immediate(preview)
                            case .pending(var map):
                                if Task.isCancelled {
                                    return .cancelled
                                }
                                map[waiterID] = continuation
                                state = .pending(map)
                                return .registered
                        }
                    }
                    switch registration {
                        case .immediate(let preview):
                            continuation.resume(returning: preview)
                        case .cancelled:
                            continuation.resume(returning: nil)
                        case .registered:
                            break
                    }
                }
            } onCancel: {
                cancelWaiter(id: waiterID)
            }
        }
    }

    private let upstream: any KeepTalkingLinkPreviewFetching
    private let lifetime: Duration
    private let capacity: Int
    private let entries = NIOLockedValueBox<[URL: Entry]>([:])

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
        if Task.isCancelled {
            return nil
        }
        let now = ContinuousClock.now
        let (entry, shouldStart) = entries.withLockedValue { entries -> (Entry, Bool) in
            entries = entries.filter { now - $0.value.startedAt < lifetime }
            if let existing = entries[url] { return (existing, false) }

            let created = Entry(startedAt: now)
            if entries.count >= capacity,
                let oldest = entries.min(by: { $0.value.startedAt < $1.value.startedAt })?.key
            {
                entries.removeValue(forKey: oldest)
            }
            entries[url] = created
            return (created, true)
        }
        if shouldStart {
            let upstream = self.upstream
            Task.detached {
                let result = await upstream.preview(for: url)
                entry.complete(with: result)
            }
        }
        return await entry.wait()
    }
}
