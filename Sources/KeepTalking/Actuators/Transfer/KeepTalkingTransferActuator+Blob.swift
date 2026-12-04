import Crypto
import FluentKit
import Foundation

extension KeepTalkingTransferActuator {
    static let blobStreamChunkSize = 128 * 1024

    @KeepTalkingOperation
    private static func upsertBlobRecord(
        _ kt: KeepTalkingClientContext,
        blobID: String,
        relativePath: String?,
        availability: KeepTalkingBlobAvailability,
        mimeType: String,
        byteCount: Int,
        receivedBytes: Int
    ) async throws {
        if let existing = try await KeepTalkingBlobRecord.query(on: kt.localStore.database)
            .filter(\.$id, .equal, blobID)
            .first()
        {
            existing.relativePath = relativePath ?? existing.relativePath
            existing.availability = availability
            existing.mimeType = mimeType
            existing.byteCount = byteCount
            existing.receivedBytes = max(existing.receivedBytes, receivedBytes)
            existing.lastAccessedAt = Date()
            try await existing.save(on: kt.localStore.database)

            return
        }

        let record = KeepTalkingBlobRecord(
            blobID: blobID,
            relativePath: relativePath,
            availability: availability,
            mimeType: mimeType,
            byteCount: byteCount,
            receivedBytes: receivedBytes,
            lastAccessedAt: Date()
        )
        try await record.save(on: kt.localStore.database)
    }

    /// Stores `data` in this client's blob store and records it in the database.
    @KeepTalkingOperation(.public)
    private static func storeBlob(
        _ kt: KeepTalkingClientContext,
        _ data: Data,
        mimeType: String,
        pathExtension: String? = nil
    ) async throws -> String {
        try await KeepTalkingTransferActuator.storeBlob(
            data,
            mimeType: mimeType,
            pathExtension: pathExtension,
            blobStore: kt.blobStore
        )(kt.database)
    }

    @KeepTalkingOperation
    private static func ensureBlobRecordPlaceholder(
        _ kt: KeepTalkingClientContext,
        for attachment: KeepTalkingContextAttachment
    ) async throws {
        let blobID = attachment.blobID
        guard
            try await KeepTalkingBlobRecord.query(on: kt.localStore.database)
                .filter(\.$id, .equal, blobID)
                .first() == nil
        else {
            return
        }

        let record = KeepTalkingBlobRecord(
            blobID: blobID,
            relativePath: nil,
            availability: .missing,
            mimeType: attachment.mimeType,
            byteCount: attachment.byteCount,
            receivedBytes: 0
        )
        try await record.save(on: kt.localStore.database)
    }

    @KeepTalkingOperation
    private static func requestAttachmentBlobsIfNeeded(
        _ kt: KeepTalkingClientContext,
        for attachments: [KeepTalkingContextAttachment],
        in contextID: UUID
    ) async throws {
        try await announceWantedBlobs(
            try await missingBlobIDs(for: attachments)(kt),
            in: contextID
        )(kt)
    }

    @KeepTalkingOperation
    private static func requestRecentMissingAttachmentBlobs(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        since: Date
    ) async throws {
        let attachments = try await recentAttachments(kt, in: contextID, since: since)
        try await announceWantedBlobs(
            try await missingBlobIDs(for: attachments)(kt),
            in: contextID
        )(kt)
    }

    @KeepTalkingOperation
    private static func missingBlobIDs(
        _ kt: KeepTalkingClientContext,
        for attachments: [KeepTalkingContextAttachment]
    ) async throws -> [String] {
        var seen = Set<String>()
        var missing: [String] = []
        for attachment in attachments where seen.insert(attachment.blobID).inserted {
            if try await !isBlobReady(blobID: attachment.blobID)(kt) {
                missing.append(attachment.blobID)
            }
        }

        return missing
    }

    @KeepTalkingOperation
    private static func requestBlobsIfMissing(
        _ kt: KeepTalkingClientContext,
        _ blobIDs: some Sequence<String> & Sendable,
        in contextID: UUID
    ) async {
        do {
            var missing: [String] = []
            for blobID in Set(blobIDs).sorted()
            where try await !isBlobReady(blobID: blobID)(kt) {
                missing.append(blobID)
            }
            try await announceWantedBlobs(missing, in: contextID)(kt)
        } catch {
            kt.client.debug("blob request failed error=\(error.localizedDescription)")
        }
    }

    @KeepTalkingOperation
    private static func announceWantedBlobs(
        _ kt: KeepTalkingClientContext,
        _ blobIDs: [String],
        in contextID: UUID
    ) async throws {
        guard !blobIDs.isEmpty else { return }
        let due = await kt.blobPulls.dueForAnnouncement(blobIDs)
        guard !due.isEmpty else { return }
        try sendEnvelope(
            KeepTalkingBlobTransferEnvelope(
                context: contextID,
                sender: kt.config.node,
                recipient: nil,
                step: .wanted(due.map { .attachment(blobID: $0) })
            )
        )(kt)
    }

    @KeepTalkingOperation
    private static func requestRecentMissingAttachmentRecords(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        since: Date,
        from recipient: UUID
    ) async throws {
        let messageIDs = try await recentMessageIDsLackingAttachments(
            kt,
            in: contextID,
            since: since
        )
        guard !messageIDs.isEmpty else { return }

        let request = KeepTalkingContextSyncAttachmentRecordsRequest(
            context: contextID,
            requester: kt.config.node,
            recipient: recipient,
            messageIDs: messageIDs
        )
        try sendEnvelope(
            KeepTalkingContextSyncEnvelope.attachmentRecordsRequest(request)
        )(kt)
    }

    private static func recentMessageIDsLackingAttachments(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        since: Date
    ) async throws -> [UUID] {
        let messages = try await KeepTalkingContextMessage.query(on: kt.localStore.database)
            .filter(\.$context.$id, .equal, contextID)
            .with(\.$attachments)
            .all()

        return messages.compactMap { message -> UUID? in
            guard let id = message.id,
                message.timestamp >= since,
                message.attachments.isEmpty,
                case .node(let senderID) = message.sender,
                senderID != kt.config.node
            else { return nil }
            return id
        }
    }

    @KeepTalkingOperation
    private static func handleBlobTransferEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingBlobTransferEnvelope
    ) async {
        guard envelope.sender != kt.config.node else { return }
        if let recipient = envelope.recipient, recipient != kt.config.node { return }
        switch envelope.step {
            case .wanted(let items):
                await offerHeldBlobs(
                    kt,
                    items,
                    to: envelope.sender,
                    in: envelope.context
                )
            case .offer(let offered):
                await pullOffered(
                    kt,
                    offered,
                    from: envelope.sender,
                    in: envelope.context
                )
            case .pull(let item, let offset):
                kt.client.trackBackgroundTask { [weak client = kt.client] in
                    guard !Task.isCancelled, let client else { return }
                    await servePull(
                        client.context,
                        item,
                        offset: offset,
                        to: envelope.sender,
                        in: envelope.context
                    )
                }
            case .unavailable(.attachment(let blobID)):
                guard await kt.blobPulls.isPulling(blobID, from: envelope.sender) else {
                    return
                }
                await kt.blobPulls.finish(blobID)
            case .unavailable(.oneTimeBlob(let transferID)):
                guard
                    await kt.oneTimeBlobAssembler.isPulling(
                        transferID,
                        from: envelope.sender
                    )
                else { return }
                await kt.oneTimeBlobAssembler.pullFailed(
                    transferID,
                    error: KeepTalkingOneTimeBlobError.unavailable(transferID)
                )
        }
    }

    private static func offerHeldBlobs(
        _ kt: KeepTalkingClientContext,
        _ items: [KeepTalkingBlobTransferEnvelope.Item],
        to requester: UUID,
        in contextID: UUID
    ) async {
        var offered: [KeepTalkingBlobTransferEnvelope.Offered] = []
        for case .attachment(let blobID) in items {
            guard (try? await isBlobReady(blobID: blobID)(kt)) == true,
                let record = try? await blobRecord(for: blobID)(kt)
            else { continue }
            offered.append(.init(item: .attachment(blobID: blobID), byteCount: record.byteCount))
        }
        guard !offered.isEmpty else { return }
        try? sendEnvelope(
            KeepTalkingBlobTransferEnvelope(
                context: contextID,
                sender: kt.config.node,
                recipient: requester,
                step: .offer(offered)
            )
        )(kt)
    }

    private static func pullOffered(
        _ kt: KeepTalkingClientContext,
        _ offered: [KeepTalkingBlobTransferEnvelope.Offered],
        from holder: UUID,
        in contextID: UUID
    ) async {
        for offer in offered {
            guard case .attachment(let blobID) = offer.item,
                (try? await isBlobReady(blobID: blobID)(kt)) == false,
                await kt.blobPulls.claim(blobID, from: holder)
            else { continue }
            kt.connection.expectBlobStream(from: holder)
            do {
                try sendEnvelope(
                    KeepTalkingBlobTransferEnvelope(
                        context: contextID,
                        sender: kt.config.node,
                        recipient: holder,
                        step: .pull(
                            offer.item,
                            offset: partialByteCount(kt, blobID: blobID)
                        )
                    )
                )(kt)
            } catch {
                await kt.blobPulls.finish(blobID)
                kt.client.debug(
                    "blob pull failed blob=\(blobID) error=\(error.localizedDescription)"
                )
            }
        }
    }

    static func partialByteCount(_ kt: KeepTalkingClientContext, blobID: String) -> Int {
        guard let url = try? kt.blobStore.partialFileURL(for: blobID),
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return 0 }

        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    private static func servePull(
        _ kt: KeepTalkingClientContext,
        _ item: KeepTalkingBlobTransferEnvelope.Item,
        offset: Int,
        to requester: UUID,
        in contextID: UUID
    ) async {
        do {
            switch item {
                case .attachment(let blobID):
                    guard (try? await isBlobReady(blobID: blobID)(kt)) == true,
                        let record = try await blobRecord(for: blobID)(kt),
                        let relativePath = record.relativePath
                    else { throw KeepTalkingBlobStoreError.blobNotFound(blobID) }
                    try await streamAttachmentBlob(
                        kt,
                        kt.blobStore.fileURL(forRelativePath: relativePath),
                        header: KeepTalkingBlobStreamHeader(
                            item: item,
                            offset: offset,
                            byteCount: record.byteCount,
                            mimeType: record.mimeType,
                            pathExtension: blobPathExtension(from: relativePath)
                        ),
                        to: requester
                    )
                case .oneTimeBlob(let transferID):
                    guard
                        let entry = await kt.oneTimeBlobOutbox.entry(
                            for: transferID,
                            requester: requester
                        )
                    else {
                        throw KeepTalkingOneTimeBlobError.unavailable(transferID)
                    }
                    try await streamOneTimeBlob(
                        entry,
                        transferID: transferID,
                        fromChunk: offset
                    )(kt)
            }
        } catch {
            kt.client.debug(
                "blob serve failed item=\(item) to=\(requester.uuidString.prefix(8)) error=\(error.localizedDescription)"
            )
            try? sendEnvelope(
                KeepTalkingBlobTransferEnvelope(
                    context: contextID,
                    sender: kt.config.node,
                    recipient: requester,
                    step: .unavailable(item)
                )
            )(kt)
        }
    }

    private static func streamAttachmentBlob(
        _ kt: KeepTalkingClientContext,
        _ fileURL: URL,
        header: KeepTalkingBlobStreamHeader,
        to requester: UUID
    ) async throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(max(header.offset, 0)))
        let writer = try await kt.connection.openBlobStream(
            to: requester,
            header: try JSONEncoder().encode(header)
        )
        do {
            while let chunk = try handle.read(upToCount: blobStreamChunkSize), !chunk.isEmpty {
                try await writer.write(chunk)
            }
            try await writer.finish()
        } catch {
            writer.cancel()
            throw error
        }
    }

    @KeepTalkingOperation
    private static func handleIncomingBlobStream(
        _ kt: KeepTalkingClientContext,
        _ reader: any KeepTalkingBlobStreamReader,
        from holder: UUID
    ) async {
        guard
            let header = try? JSONDecoder().decode(
                KeepTalkingBlobStreamHeader.self,
                from: reader.header
            )
        else {
            reader.cancel()

            return
        }
        switch header.item {
            case .attachment(let blobID):
                await receiveAttachmentBlob(
                    kt,
                    blobID,
                    header: header,
                    reader: reader,
                    from: holder
                )
            case .oneTimeBlob(let transferID):
                await receiveOneTimeBlob(
                    transferID,
                    header: header,
                    reader: reader,
                    from: holder
                )(kt)
        }
    }
}
