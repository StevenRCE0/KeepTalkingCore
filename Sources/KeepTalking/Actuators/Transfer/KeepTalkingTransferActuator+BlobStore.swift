import Crypto
import FluentKit
import Foundation

extension KeepTalkingTransferActuator {
    static func receiveAttachmentBlob(
        _ kt: KeepTalkingClientContext,
        _ blobID: String,
        header: KeepTalkingBlobStreamHeader,
        reader: any KeepTalkingBlobStreamReader,
        from holder: UUID
    ) async {
        guard await kt.blobPulls.isPulling(blobID, from: holder) else {
            reader.cancel()
            return
        }
        do {
            try await appendAttachmentStream(kt, blobID, header: header, reader: reader)
        } catch {
            reader.cancel()
            kt.client.debug("blob receive failed blob=\(blobID) error=\(error.localizedDescription)")
        }
        await kt.blobPulls.finish(blobID)
    }

    private static func appendAttachmentStream(
        _ kt: KeepTalkingClientContext,
        _ blobID: String,
        header: KeepTalkingBlobStreamHeader,
        reader: any KeepTalkingBlobStreamReader
    ) async throws {
        let mimeType = header.mimeType ?? "application/octet-stream"
        let byteCount = max(header.byteCount, 0)
        let restart = header.offset == 0
        guard restart || header.offset == partialByteCount(kt, blobID: blobID) else {
            throw KeepTalkingBlobStoreError.blobNotFound(blobID)
        }
        var received = header.offset
        var isFirstChunk = true
        let progressStep = max(blobStreamChunkSize, byteCount / 100)
        while let chunk = try await reader.next() {
            let previous = received
            received = try kt.blobStore.appendPartial(
                data: chunk,
                blobID: blobID,
                reset: restart && isFirstChunk
            )
            isFirstChunk = false
            guard received <= byteCount else { throw KeepTalkingBlobStoreError.blobNotFound(blobID) }
            try await upsertBlobRecord(
                blobID: blobID,
                relativePath: nil,
                availability: .partial,
                mimeType: mimeType,
                byteCount: byteCount,
                receivedBytes: received
            )(kt)
            if previous == header.offset || received / progressStep != previous / progressStep {
                kt.client.notifyBlobAvailabilityChange(contextID: kt.config.contextID, blobID: blobID)
            }
        }
        let pathExtension = normalizedPathExtension(header.pathExtension)
        let stored: (relativePath: String, fileURL: URL)
        if byteCount == 0 {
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
                kt.client.notifyBlobAvailabilityChange(contextID: kt.config.contextID, blobID: blobID)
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
        kt.client.notifyBlobAvailabilityChange(contextID: kt.config.contextID, blobID: blobID)
    }

    static func recentAttachments(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        since: Date
    ) async throws -> [KeepTalkingContextAttachment] {
        let attachments = try await KeepTalkingContextAttachment.query(on: kt.localStore.database)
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
        _ kt: KeepTalkingClientContext,
        for blobID: String
    ) async throws -> KeepTalkingBlobRecord? {
        try await KeepTalkingBlobRecord.query(on: kt.localStore.database)
            .filter(\.$id, .equal, blobID)
            .first()
    }

    @KeepTalkingOperation
    private static func isBlobReady(
        _ kt: KeepTalkingClientContext,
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
            var pruned: [String] = []
            for blobID in candidateBlobIDs.subtracting(claimed).sorted() {
                let record = try await KeepTalkingBlobRecord.query(on: database)
                    .filter(\.$id, .equal, blobID)
                    .first()
                try? blobStore.remove(
                    blobID: blobID,
                    relativePath: record?.relativePath
                )
                try await record?.delete(on: database)
                pruned.append(blobID)
            }
            return pruned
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
