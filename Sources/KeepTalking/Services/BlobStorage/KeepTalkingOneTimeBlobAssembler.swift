import Foundation

/// Receives and reassembles inbound one-time blobs (OTBs) pulled from their
/// holders. Each transfer gets a private temp directory; each encrypted chunk
/// is written as its own file (named by chunk index, so ordering and
/// boundaries are intrinsic). Only a transfer this node is pulling, from the
/// holder it asked, takes chunks.
/// Nothing here touches the blob store, blob records, or context attachments —
/// the bytes stay ciphertext until `KeepTalkingClient` materializes them with
/// the unsealed key (which also verifies the sender).
struct KeepTalkingOneTimeBlobWindow: Equatable, Sendable {
    let fromChunk: Int
    let count: Int
}

actor KeepTalkingOneTimeBlobAssembler {
    private struct Transfer {
        let directory: URL
        var receivedIndices: Set<Int> = []
        var expectedChunkCount: Int?
        var windowSize = 1
        var requested = 0
        var totalBytes: Int = 0
        var lastActivity: Date = Date()
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

        var isComplete: Bool {
            guard let expectedChunkCount else { return false }
            return receivedIndices == Set(0..<expectedChunkCount)
        }
    }

    private let baseDirectory: URL
    private let maxConcurrentTransfers: Int
    private let maxTransferBytes: Int
    private var transfers: [UUID: Transfer] = [:]
    private var pulls: [UUID: UUID] = [:]
    private var discarded: Set<UUID> = []
    private static let maxDiscardedTombstones = 4_096

    init(
        baseDirectory: URL? = nil,
        maxConcurrentTransfers: Int = 64,
        maxTransferBytes: Int = 512 * 1024 * 1024
    ) {
        self.baseDirectory =
            baseDirectory
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("kt-otb-inbound", isDirectory: true)
        self.maxConcurrentTransfers = maxConcurrentTransfers
        self.maxTransferBytes = maxTransferBytes
    }

    /// Records a chunk of a transfer this node is pulling from `holder`, and
    /// returns the next window to ask for once enough of the last one arrived.
    @discardableResult
    func appendChunk(
        transferID: UUID,
        chunkIndex: Int,
        payload: Data,
        from holder: UUID
    ) -> KeepTalkingOneTimeBlobWindow? {
        reapStale()
        guard pulls[transferID] == holder, var transfer = transfers[transferID],
            let expected = transfer.expectedChunkCount, (0..<expected).contains(chunkIndex)
        else { return nil }
        transfer.lastActivity = Date()
        guard !transfer.receivedIndices.contains(chunkIndex) else {
            transfers[transferID] = transfer
            return nil
        }
        guard transfer.totalBytes + payload.count <= maxTransferBytes else {
            transfers[transferID] = transfer
            discard(transferID: transferID, error: KeepTalkingOneTimeBlobError.transferTimedOut(transferID))
            return nil
        }
        let chunkURL = transfer.directory.appendingPathComponent(chunkFilename(chunkIndex), isDirectory: false)
        if (try? payload.write(to: chunkURL, options: .atomic)) != nil {
            transfer.receivedIndices.insert(chunkIndex)
            transfer.totalBytes += payload.count
        }
        transfers[transferID] = transfer
        guard !transfer.isComplete else {
            pulls[transferID] = nil
            resumeIfComplete(transferID)
            return nil
        }

        return nextWindow(transferID)
    }

    /// Starts pulling `transferID` from `holder`, `chunkCount` chunks asked for
    /// `window` at a time. Returns the first window, or nil when a pull of it
    /// is already in flight, it's complete (an empty blob is at once), it was
    /// discarded, or too many transfers are open.
    func beginPull(
        _ transferID: UUID,
        from holder: UUID,
        chunkCount: Int,
        window: Int
    ) -> KeepTalkingOneTimeBlobWindow? {
        reapStale()
        guard !discarded.contains(transferID), pulls[transferID] == nil, transfers[transferID]?.isComplete != true,
            transfers[transferID] != nil || transfers.count < maxConcurrentTransfers
        else { return nil }
        var transfer = transfers[transferID] ?? makeTransfer(transferID)
        transfer.expectedChunkCount = max(chunkCount, 0)
        transfer.windowSize = max(window, 1)
        transfer.requested = 0
        transfer.lastActivity = Date()
        transfers[transferID] = transfer
        guard !transfer.isComplete else {
            resumeIfComplete(transferID)
            return nil
        }
        pulls[transferID] = holder

        return nextWindow(transferID)
    }

    /// Whether `transferID` is being pulled from `holder`.
    func isPulling(_ transferID: UUID, from holder: UUID) -> Bool {
        pulls[transferID] == holder
    }

    /// The pull broke or the holder refused it: drop what it delivered and
    /// fail the waiters with `error`, so a materialize can pull again.
    func pullFailed(_ transferID: UUID, error: Error) {
        pulls[transferID] = nil
        guard let transfer = transfers.removeValue(forKey: transferID) else { return }
        try? FileManager.default.removeItem(at: transfer.directory)
        for (_, continuation) in transfer.waiters { continuation.resume(throwing: error) }
    }

    /// How many chunks of `transferID` arrived, or nil once it isn't being
    /// pulled from `holder`.
    func receivedCount(_ transferID: UUID, from holder: UUID) -> Int? {
        guard pulls[transferID] == holder else { return nil }

        return transfers[transferID]?.receivedIndices.count
    }

    /// A window from the first missing chunk, to ask for again after a stall.
    func resumeWindow(_ transferID: UUID, from holder: UUID) -> KeepTalkingOneTimeBlobWindow? {
        guard pulls[transferID] == holder, var transfer = transfers[transferID],
            let expected = transfer.expectedChunkCount,
            let first = (0..<expected).first(where: { !transfer.receivedIndices.contains($0) })
        else { return nil }
        let count = min(transfer.windowSize, expected - first)
        transfer.requested = max(transfer.requested, first + count)
        transfers[transferID] = transfer

        return .init(fromChunk: first, count: count)
    }

    /// Discards transfers idle beyond the bound so an abandoned/unreferenced OTB
    /// (chunks streamed for a transferID no action call ever materializes) can't
    /// hold a concurrency slot + temp bytes until process restart. Bounded by
    /// `maxConcurrentTransfers`, so iterating on each frame is cheap.
    private func reapStale() {
        let cutoff = Date().addingTimeInterval(-Self.idleTimeout)
        let stale = transfers.compactMap { $0.value.lastActivity < cutoff ? $0.key : nil }
        for id in stale { discard(transferID: id) }
    }

    private static let idleTimeout: TimeInterval = 120

    /// Suspends until the transfer is fully received. Cancellation-aware: if the
    /// awaiting task is cancelled (e.g. the materialize timeout fires), the
    /// waiter is resumed with `CancellationError` so the surrounding task group
    /// can't deadlock on a parked continuation during teardown.
    func awaitCompletion(transferID: UUID) async throws {
        if let transfer = transfers[transferID], transfer.isComplete { return }
        if discarded.contains(transferID) {
            throw KeepTalkingOneTimeBlobError.transferTimedOut(transferID)
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                var transfer = transfers[transferID] ?? makeTransfer(transferID)
                if transfer.isComplete {
                    continuation.resume()
                } else {
                    transfer.waiters[waiterID] = continuation
                    transfers[transferID] = transfer
                }
            }
        } onCancel: {
            Task { await self.failWaiter(transferID: transferID, waiterID: waiterID) }
        }
    }

    /// Returns the ciphertext chunks paired with their indices, in order, so the
    /// caller can bind each chunk's index into its AEAD when decrypting.
    func orderedCiphertextChunks(transferID: UUID) throws -> [(index: Int, data: Data)] {
        guard let transfer = transfers[transferID] else {
            throw KeepTalkingOneTimeBlobError.transferTimedOut(transferID)
        }
        var chunks: [(index: Int, data: Data)] = []
        chunks.reserveCapacity(transfer.receivedIndices.count)
        for index in transfer.receivedIndices.sorted() {
            let url = transfer.directory.appendingPathComponent(
                chunkFilename(index), isDirectory: false)
            chunks.append((index, try Data(contentsOf: url)))
        }
        return chunks
    }

    /// Removes a transfer's temp directory, tombstones it, and fails any pending
    /// waiters.
    func discard(transferID: UUID, error: Error? = nil) {
        rememberDiscarded(transferID)
        pulls[transferID] = nil
        guard let transfer = transfers.removeValue(forKey: transferID) else { return }
        try? FileManager.default.removeItem(at: transfer.directory)
        let failure = error ?? KeepTalkingOneTimeBlobError.transferTimedOut(transferID)
        for (_, continuation) in transfer.waiters { continuation.resume(throwing: failure) }
    }

    // MARK: - Private

    private func failWaiter(transferID: UUID, waiterID: UUID) {
        guard var transfer = transfers[transferID],
            let continuation = transfer.waiters.removeValue(forKey: waiterID)
        else { return }
        transfers[transferID] = transfer
        continuation.resume(throwing: CancellationError())
    }

    private func rememberDiscarded(_ transferID: UUID) {
        if discarded.count >= Self.maxDiscardedTombstones { discarded.removeAll() }
        discarded.insert(transferID)
    }

    private func makeTransfer(_ transferID: UUID) -> Transfer {
        let dir = baseDirectory.appendingPathComponent(
            transferID.uuidString.lowercased(), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Transfer(directory: dir)
    }

    private func resumeIfComplete(_ transferID: UUID) {
        guard var transfer = transfers[transferID], transfer.isComplete,
            !transfer.waiters.isEmpty
        else { return }
        let waiters = transfer.waiters
        transfer.waiters = [:]
        transfers[transferID] = transfer
        for (_, continuation) in waiters { continuation.resume() }
    }

    private func nextWindow(_ transferID: UUID) -> KeepTalkingOneTimeBlobWindow? {
        guard var transfer = transfers[transferID], let expected = transfer.expectedChunkCount else { return nil }
        let outstanding = max(transfer.requested - transfer.receivedIndices.count, 0)
        guard transfer.requested < expected, outstanding * 2 <= transfer.windowSize else { return nil }
        let window = KeepTalkingOneTimeBlobWindow(
            fromChunk: transfer.requested,
            count: min(transfer.windowSize - outstanding, expected - transfer.requested)
        )
        transfer.requested += window.count
        transfers[transferID] = transfer

        return window
    }

    private func chunkFilename(_ index: Int) -> String {
        String(format: "%08d.cbin", index)
    }
}
