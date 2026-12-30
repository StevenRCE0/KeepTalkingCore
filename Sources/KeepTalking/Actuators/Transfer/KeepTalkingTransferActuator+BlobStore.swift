import Crypto
import FluentKit
import Foundation

extension KeepTalkingTransferActuator {
    static func storeReceivedBlob(
        _ kt: any KeepTalkingReceivingContext,
        _ blobID: String,
        offer: KeepTalkingBlobTransferEnvelope.Offered
    ) async throws {
        let mimeType = offer.mimeType ?? "application/octet-stream"
        let byteCount = max(offer.byteCount, 0)
        let pathExtension = normalizedPathExtension(offer.pathExtension)
        let stored: (relativePath: String, fileURL: URL)
        if byteCount == 0 {
            guard KeepTalkingTransferActuator.hexDigest(for: Data()) == blobID else {
                throw KeepTalkingBlobStoreError.blobNotFound(blobID)
            }
            stored = try kt.blobStore.put(data: Data(), blobID: blobID, pathExtension: pathExtension)
        } else {
            let partial = try kt.blobStore.partialData(blobID: blobID)
            guard partial.count == byteCount,
                KeepTalkingTransferActuator.hexDigest(for: partial) == blobID
            else {
                try? kt.blobStore.removePartial(blobID: blobID)
                try await upsertBlobRecord(
                    blobID: blobID,
                    relativePath: nil,
                    availability: .missing,
                    mimeType: mimeType,
                    byteCount: byteCount,
                    receivedBytes: 0
                )(kt)
                kt.blobArrived(blobID, in: kt.config.contextID)
                throw KeepTalkingBlobStoreError.blobNotFound(blobID)
            }
            stored = try kt.blobStore.promotePartial(blobID: blobID, pathExtension: pathExtension)
        }
        try await upsertBlobRecord(
            blobID: blobID,
            relativePath: stored.relativePath,
            availability: .ready,
            mimeType: mimeType,
            byteCount: byteCount,
            receivedBytes: byteCount
        )(kt)
        kt.blobArrived(blobID, in: kt.config.contextID)
    }

    static func recentAttachments(
        _ kt: any KeepTalkingReceivingContext,
        in contextID: UUID,
        since: Date
    ) async throws -> [KeepTalkingContextAttachment] {
        let attachments = try await KeepTalkingContextAttachment.query(on: kt.database)
            .filter(\.$context.$id, .equal, contextID)
            .all()
        return
            attachments
            .filter { $0.createdAt >= since }
            .sorted {
                if $0.createdAt != $1.createdAt {
                    return $0.createdAt < $1.createdAt
                }
                if $0.sortIndex != $1.sortIndex {
                    return $0.sortIndex < $1.sortIndex
                }
                return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
            }
    }

    @KeepTalkingOperation
    private static func blobRecord(
        _ kt: any KeepTalkingReceivingContext,
        for blobID: String
    ) async throws -> KeepTalkingBlobRecord? {
        try await KeepTalkingBlobRecord.query(on: kt.database)
            .filter(\.$id, .equal, blobID)
            .first()
    }

    @KeepTalkingOperation
    private static func isBlobReady(
        _ kt: any KeepTalkingReceivingContext,
        blobID: String
    ) async throws -> Bool {
        guard let blobRecord = try await blobRecord(for: blobID)(kt),
            blobRecord.availability == .ready
        else {
            return false
        }

        do {
            _ = try kt.blobStore.read(
                relativePath: blobRecord.relativePath,
                blobID: blobID
            )

            return true
        } catch {
            return false
        }
    }

    static func blobPathExtension(from relativePath: String?) -> String? {
        normalizedPathExtension(relativePath.map { URL(fileURLWithPath: $0).pathExtension })
    }

    private static func normalizedPathExtension(_ pathExtension: String?) -> String? {
        guard
            let pathExtension = pathExtension?.trimmingCharacters(in: .whitespacesAndNewlines),
            !pathExtension.isEmpty
        else {
            return nil
        }
        return pathExtension
    }
}

extension KeepTalkingTransferActuator {
    static func hexDigest(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The blobs `contextID`'s rows claim. Capture this before deleting the context.
    @KeepTalkingOperation(.public)
    private static func blobIDsReferenced(
        _ database: any Database,
        byContextID contextID: UUID
    ) async throws -> Set<String> {
        return Set(
            try await KeepTalkingBlobClaim.query(on: database)
                .filter(\.$context.$id == contextID)
                .all(\.$blobID)
        )
    }

    /// Stores `data` in `blobStore`, outside any context, and returns its blob ID.
    @KeepTalkingOperation(.public)
    private static func storeBlob(
        _ database: any Database,
        _ data: Data,
        mimeType: String,
        pathExtension: String? = nil,
        blobStore: KeepTalkingBlobStore
    ) async throws -> String {
        let blobID = hexDigest(for: data)
        let stored = try blobStore.put(data: data, blobID: blobID, pathExtension: pathExtension)
        let record =
            try await KeepTalkingBlobRecord.query(on: database)
            .filter(\.$id, .equal, blobID)
            .first()
            ?? KeepTalkingBlobRecord(
                blobID: blobID,
                availability: .ready,
                mimeType: mimeType,
                byteCount: data.count,
                receivedBytes: data.count
            )
        record.relativePath = stored.relativePath
        record.availability = .ready
        record.mimeType = mimeType
        record.byteCount = data.count
        record.receivedBytes = data.count
        record.lastAccessedAt = Date()
        try await record.save(on: database)
        return blobID
    }

    /// Drops the records no owner in `database` claims and returns their blob IDs. A file
    /// goes with its record unless another database still uses it.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func pruneStrayBlobs(
        _ database: any Database,
        among candidateBlobIDs: Set<String>,
        blobStore: KeepTalkingBlobStore
    ) async throws -> [String] {
        guard !candidateBlobIDs.isEmpty else { return [] }

        return try await withDatabase(database, lane: .background) { database in
            let claimed = try await KeepTalkingBlobClaim.claimed(among: candidateBlobIDs, on: database)
            let strayBlobIDs = candidateBlobIDs.subtracting(claimed).sorted()
            guard !strayBlobIDs.isEmpty else { return [] }

            var relativePaths: [String: String] = [:]
            for blobID in strayBlobIDs {
                let record = try await KeepTalkingBlobRecord.query(on: database)
                    .filter(\.$id, .equal, blobID)
                    .first()
                relativePaths[blobID] = record?.relativePath
                try await record?.delete(on: database)
            }
            if let held = try? await blobStore.blobsHeldElsewhere() {
                for blobID in strayBlobIDs where !held.contains(blobID) {
                    try? blobStore.remove(blobID: blobID, relativePath: relativePaths[blobID])
                }
            }
            return strayBlobIDs
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func pruneAllStrayBlobs(
        _ database: any Database,
        blobStore: KeepTalkingBlobStore
    ) async throws -> [String] {
        return try await withDatabase(database, lane: .background) { database in
            let allBlobIDs = try await KeepTalkingBlobRecord.query(on: database)
                .all(\.$id)
                .compactMap { $0 }
            return try await pruneStrayBlobs(
                among: Set(allBlobIDs),
                blobStore: blobStore
            )(database)
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func pruneOrphanBlobFiles(
        _ database: any Database,
        blobStore: KeepTalkingBlobStore
    ) async throws -> (removedCount: Int, freedBytes: Int) {
        return try await withDatabase(database, lane: .background) { database in
            let records = try await KeepTalkingBlobRecord.query(on: database).all()
            return try blobStore.pruneOrphanFiles(
                keepRelativePaths: Set(records.compactMap { $0.relativePath }),
                keepBlobIDs: Set(records.compactMap { $0.id })
            )
        }
    }

    @KeepTalkingOperation
    private static func blobRecordsByBlobID(
        _ database: any Database,
        _ blobIDs: [String]
    ) async throws -> [String: KeepTalkingBlobRecord] {
        let uniqueBlobIDs = Array(Set(blobIDs))
        guard !uniqueBlobIDs.isEmpty else {
            return [:]
        }

        let records = try await KeepTalkingBlobRecord.query(on: database)
            .filter(\.$id ~~ uniqueBlobIDs)
            .all()

        return Dictionary(
            uniqueKeysWithValues: records.compactMap { record in
                guard let blobID = record.id else {
                    return nil
                }
                return (blobID, record)
            }
        )
    }
}
