import Foundation

/// Stores inbound one-time blobs (OTBs) while they're pulled: each transfer
/// gets a private temp directory and each encrypted chunk its own file, named
/// by chunk index. The pull itself (holder, windows, retries) is the shared
/// `KeepTalkingBlobPulls`; this keeps the chunks, says how many of a
/// transfer's leading chunks are already here, and wakes whoever awaits its
/// completion. Nothing here touches the blob store, blob records, or context
/// attachments — the bytes stay ciphertext until `KeepTalkingClient`
/// materializes them with the unsealed key (which also verifies the sender).
actor KeepTalkingOneTimeBlobAssembler {
    private struct Transfer {
        let directory: URL
        var receivedIndices: Set<Int> = []
        var expectedChunkCount: Int?
        var totalBytes: Int = 0
        var lastActivity: Date = Date()
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

        var isComplete: Bool {
            guard let expectedChunkCount else { return false }
            return receivedIndices.count == expectedChunkCount
                && receivedIndices.allSatisfy { (0..<expectedChunkCount).contains($0) }
        }

        var storedPrefix: Int {
            var count = 0
            while receivedIndices.contains(count) { count += 1 }
            return count
        }
    }

    private let baseDirectory: URL
    private let maxConcurrentTransfers: Int
    private let maxTransferBytes: Int
    private var transfers: [UUID: Transfer] = [:]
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

    /// Gets `transferID` ready to take `chunkCount` chunks and returns how many
    /// of its leading chunks are already stored, for the pull to start after.
    /// Nil when it's complete (an empty blob is at once), was discarded, or too
    /// many transfers are open.
    func prepare(_ transferID: UUID, chunkCount: Int) -> Int? {
        reapStale()
        guard !discarded.contains(transferID), transfers[transferID]?.isComplete != true,
            transfers[transferID] != nil || transfers.count < maxConcurrentTransfers
        else { return nil }
        var transfer = transfers[transferID] ?? makeTransfer(transferID)
        transfer.expectedChunkCount = max(chunkCount, 0)
        transfer.lastActivity = Date()
        transfers[transferID] = transfer
        guard !transfer.isComplete else {
            resumeIfComplete(transferID)
            return nil
        }

        return transfer.storedPrefix
    }

    /// Writes chunks the pull handed on, and wakes the waiters once all are in.
    func store(_ transferID: UUID, _ chunks: [(index: Int, data: Data)]) {
        guard !chunks.isEmpty, var transfer = transfers[transferID],
            let expected = transfer.expectedChunkCount
        else { return }
        transfer.lastActivity = Date()
        for chunk in chunks
        where (0..<expected).contains(chunk.index) && !transfer.receivedIndices.contains(chunk.index) {
            guard transfer.totalBytes + chunk.data.count <= maxTransferBytes else {
                transfers[transferID] = transfer
                discard(transferID: transferID, error: KeepTalkingOneTimeBlobError.transferTimedOut(transferID))
                return
            }
            let chunkURL = transfer.directory.appendingPathComponent(chunkFilename(chunk.index), isDirectory: false)
            if (try? chunk.data.write(to: chunkURL, options: .atomic)) != nil {
                transfer.receivedIndices.insert(chunk.index)
                transfer.totalBytes += chunk.data.count
            }
        }
        transfers[transferID] = transfer
        resumeIfComplete(transferID)
    }

    /// The pull broke or the holder refused it: fail the waiters with `error`,
    /// so a materialize can pull again from the chunks already here.
    func pullFailed(_ transferID: UUID, error: Error) {
        guard var transfer = transfers[transferID] else { return }
        let waiters = transfer.waiters
        transfer.waiters = [:]
        transfers[transferID] = transfer
        for (_, continuation) in waiters { continuation.resume(throwing: error) }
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

    private func chunkFilename(_ index: Int) -> String {
        String(format: "%08d.cbin", index)
    }
}
