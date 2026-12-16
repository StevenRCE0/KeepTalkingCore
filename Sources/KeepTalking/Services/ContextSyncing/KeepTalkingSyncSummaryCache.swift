import FluentKit
import Foundation
import NIOConcurrencyHelpers

/// The last summary of each conversation, good until its `sync_revision` moves.
final class KeepTalkingSyncSummaryCache: Sendable {
    private struct Key: Hashable {
        let context: UUID
        let chunkSize: Int
    }

    private struct Entry {
        let revision: Int
        let summary: KeepTalkingContextSyncMetadata
    }

    private let entries = NIOLockedValueBox<[Key: Entry]>([:])
    private let scans = NIOLockedValueBox(0)

    /// Summaries built so far, for tests.
    var scanCount: Int { scans.withLockedValue { $0 } }

    /// Reads the revision before the rows: a write landing in between then
    /// costs another scan, never a stale summary.
    func summary(
        of context: UUID, chunkSize: Int, on database: any Database,
        scan: () async throws -> KeepTalkingContextSyncMetadata
    ) async throws -> KeepTalkingContextSyncMetadata {
        let key = Key(context: context, chunkSize: chunkSize)
        // Null until the first change after the migration, which makes it 1.
        let revision =
            try await KeepTalkingContext.query(on: database)
            .filter(\.$id == context)
            .all(\.$syncRevision).first.flatMap(\.self) ?? 0
        if let entry = entries.withLockedValue({ $0[key] }), entry.revision == revision {
            return entry.summary
        }
        let summary = try await scan()
        scans.withLockedValue { $0 += 1 }
        entries.withLockedValue { $0[key] = Entry(revision: revision, summary: summary) }
        return summary
    }
}
