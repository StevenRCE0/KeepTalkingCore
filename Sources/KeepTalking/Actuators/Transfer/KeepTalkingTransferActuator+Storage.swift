import FluentKit
import Foundation

public struct KeepTalkingStoredFile: Identifiable, Hashable, Sendable {
    public let blobID: String
    public let relativePath: String?
    public let filename: String
    public let mimeType: String
    public let byteCount: Int
    public let isOwn: Bool

    public var id: String { blobID }
}

public struct KeepTalkingStorageUsage: Equatable, Sendable {
    public var imageBytes = 0
    public var otherFileBytes = 0
    public var filesByContextID: [UUID: [KeepTalkingStoredFile]] = [:]
}

extension KeepTalkingTransferActuator {
    @KeepTalkingOperation(.public)
    private static func storageUsage(
        _ database: any Database,
        selfNodeID: UUID
    ) async throws -> KeepTalkingStorageUsage {
        try await withDatabase(database, lane: .background) { database in
            let records = try await KeepTalkingBlobRecord.query(on: database)
                .filter(\.$availability == .ready)
                .all()
            var usage = KeepTalkingStorageUsage()
            for record in records {
                if record.mimeType.hasPrefix("image/") {
                    usage.imageBytes += record.byteCount
                } else {
                    usage.otherFileBytes += record.byteCount
                }
            }
            usage.filesByContextID = try await removableFiles(among: records, selfNodeID: selfNodeID, on: database)
            return usage
        }
    }

    /// Marks a conversation's files removed and returns them. The caller deletes
    /// the bytes, because other identities may share the same file on disk.
    @KeepTalkingOperation(.public)
    private static func markFilesRemoved(
        _ database: any Database,
        in contextID: UUID,
        includingOwn: Bool,
        selfNodeID: UUID
    ) async throws -> [KeepTalkingStoredFile] {
        try await withDatabase(database, lane: .background) { database in
            try await database.transaction { database in
                let records = try await KeepTalkingBlobRecord.query(on: database)
                    .filter(\.$availability == .ready)
                    .all()
                let files = try await removableFiles(among: records, selfNodeID: selfNodeID, on: database)[
                    contextID, default: []
                ]
                .filter { includingOwn || !$0.isOwn }
                let removed = Set(files.map(\.blobID))
                for record in records where record.id.map(removed.contains) == true {
                    record.availability = .removed
                    record.relativePath = nil
                    record.receivedBytes = 0
                    try await record.save(on: database)
                }
                return files
            }
        }
    }

    private static func removableFiles(
        among records: [KeepTalkingBlobRecord],
        selfNodeID: UUID,
        on database: any Database
    ) async throws -> [UUID: [KeepTalkingStoredFile]] {
        let claims = Dictionary(
            grouping: try await KeepTalkingBlobClaim.query(on: database).all(), by: \.blobID)
        let attachments = Dictionary(
            grouping: try await KeepTalkingContextAttachment.query(on: database).all(), by: \.blobID)

        var files: [UUID: [KeepTalkingStoredFile]] = [:]
        for record in records {
            guard let blobID = record.id,
                let claims = claims[blobID],
                claims.allSatisfy({ $0.$attachment.id != nil }),
                let held = attachments[blobID],
                let first = held.first,
                held.allSatisfy({ $0.$context.id == first.$context.id })
            else { continue }
            files[first.$context.id, default: []].append(
                KeepTalkingStoredFile(
                    blobID: blobID,
                    relativePath: record.relativePath,
                    filename: first.filename,
                    mimeType: record.mimeType,
                    byteCount: record.byteCount,
                    isOwn: held.contains { $0.sender.mayBeOwn(selfNodeID) }
                )
            )
        }
        return files.mapValues { $0.sorted { $0.byteCount > $1.byteCount } }
    }
}

extension KeepTalkingContextMessage.Sender {
    /// An agent message that names no node counts as own, so its file is never taken for a received one.
    fileprivate func mayBeOwn(_ selfNodeID: UUID) -> Bool {
        switch self {
            case .node(let node): node == selfNodeID
            case .autonomous(_, let node, _): node == nil || node == selfNodeID
        }
    }
}
