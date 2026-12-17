import Foundation
import NIOConcurrencyHelpers

/// One conversation's sync requests in flight, and the results they wait for.
public final class KeepTalkingSyncExchange: Sendable {
    let summaries = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncSummaryResult>()
    let messages = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncMessagesResult>()
    let transcriptSummaries = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncTranscriptSummaryResult>()
    let transcriptLines = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncTranscriptLinesResult>()
    let sideNotePages = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncSideNotesPageResult>()
    let messageDeletionPages = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncMessageDeletionsPageResult>()
    let singleFlight = KeepTalkingContextSyncSingleFlight()
    private let generation = NIOLockedValueBox<(open: UInt64?, last: UInt64)>((nil, 0))
    private let failures = NIOLockedValueBox<[UUID: Int]>([:])

    /// How long to wait before syncing with `node` again after a failure; nil
    /// once it failed too often in a row. The periodic sync still runs.
    func retryDelay(after node: UUID) -> Duration? {
        failures.withLockedValue { failures in
            failures[node, default: 0] += 1
            let count = failures[node, default: 1]
            return count <= 5 ? .seconds(1 << count) : nil
        }
    }

    func succeeded(with node: UUID) {
        failures.withLockedValue { $0[node] = nil }
    }

    /// Nil while closed.
    var openGeneration: UInt64? { generation.withLockedValue { $0.open } }

    func isOpen(_ generation: UInt64) -> Bool { openGeneration == generation }

    /// Takes requests again. What an earlier opening started stays over.
    func open() -> UInt64 {
        let next = generation.withLockedValue { $0.last + 1 }
        open(generation: next)
        return next
    }

    func open(generation: UInt64) {
        self.generation.withLockedValue { $0 = (generation, max($0.last, generation)) }
        failures.withLockedValue { $0 = [:] }
        summaries.open(generation: generation)
        messages.open(generation: generation)
        transcriptSummaries.open(generation: generation)
        transcriptLines.open(generation: generation)
        sideNotePages.open(generation: generation)
        messageDeletionPages.open(generation: generation)
        singleFlight.open(generation: generation)
    }

    /// Refuses new requests and fails every one in flight.
    func close(error: any Error) {
        generation.withLockedValue { $0.open = nil }
        singleFlight.cancelAll()
        summaries.close(error: error)
        messages.close(error: error)
        transcriptSummaries.close(error: error)
        transcriptLines.close(error: error)
        sideNotePages.close(error: error)
        messageDeletionPages.close(error: error)
    }

    /// Whether any waiter took the failure.
    func fail(_ request: UUID, error: any Error) -> Bool {
        [
            summaries.fail(request, error: error),
            messages.fail(request, error: error),
            transcriptSummaries.fail(request, error: error),
            transcriptLines.fail(request, error: error),
            sideNotePages.fail(request, error: error),
            messageDeletionPages.fail(request, error: error),
        ].contains(true)
    }
}
