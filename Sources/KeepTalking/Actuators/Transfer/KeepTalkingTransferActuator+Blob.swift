import Crypto
import FluentKit
import Foundation

extension KeepTalkingTransferActuator {
    static let maxBlobChunksPerPull = 16
    static let blobStallCheck: Duration = .seconds(2)
    static let stalledHolderGrace: Duration = .milliseconds(1500)

    @KeepTalkingOperation
    private static func upsertBlobRecord(
        _ kt: any KeepTalkingBlobContext,
        blobID: String,
        relativePath: String?,
        availability: KeepTalkingBlobAvailability,
        mimeType: String,
        byteCount: Int,
        receivedBytes: Int
    ) async throws {
        if let existing = try await KeepTalkingBlobRecord.query(on: kt.database)
            .filter(\.$id, .equal, blobID)
            .first()
        {
            existing.relativePath = relativePath ?? existing.relativePath
            existing.availability = availability
            existing.mimeType = mimeType
            existing.byteCount = byteCount
            existing.receivedBytes = max(existing.receivedBytes, receivedBytes)
            existing.lastAccessedAt = Date()
            try await existing.save(on: kt.database)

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
        try await record.save(on: kt.database)
    }

    /// Stores `data` in this client's blob store and records it in the database.
    @KeepTalkingOperation(.public)
    private static func storeBlob(
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
        for attachment: KeepTalkingContextAttachment
    ) async throws {
        let blobID = attachment.blobID
        guard
            try await KeepTalkingBlobRecord.query(on: kt.database)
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
        try await record.save(on: kt.database)
    }

    @KeepTalkingOperation
    private static func requestAttachmentBlobsIfNeeded(
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
        for attachments: [KeepTalkingContextAttachment]
    ) async throws -> [String] {
        var seen = Set<String>()
        var missing: [String] = []
        for attachment in attachments where seen.insert(attachment.blobID).inserted {
            guard try await blobRecord(for: attachment.blobID)(kt)?.availability != .removed else { continue }
            if try await !isBlobReady(blobID: attachment.blobID)(kt) {
                missing.append(attachment.blobID)
            }
        }

        return missing
    }

    @KeepTalkingOperation
    private static func requestBlobsIfMissing(
        _ kt: any KeepTalkingBlobExchangeContext,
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
            kt.debug("blob request failed error=\(error.localizedDescription)")
        }
    }

    /// The record stays `.removed` until bytes arrive, so an unanswered request can be repeated.
    @KeepTalkingOperation(.public)
    private static func requestRemovedFile(
        _ kt: any KeepTalkingReceivingContext,
        blobID: String
    ) async throws {
        try await announceWantedBlobs([blobID], in: kt.config.contextID)(kt)
    }

    @KeepTalkingOperation
    private static func announceWantedBlobs(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ blobIDs: [String],
        in contextID: UUID
    ) async throws {
        guard !blobIDs.isEmpty else { return }
        let due = await kt.blobPulls.dueForAnnouncement(blobIDs, in: contextID)
        guard !due.isEmpty else { return }
        try sendEnvelope(
            KeepTalkingBlobTransferEnvelope(
                context: contextID,
                sender: kt.node,
                recipient: nil,
                step: .wanted(due.map { .attachment(blobID: $0) })
            )
        )(kt)
    }

    @KeepTalkingOperation
    private static func requestRecentMissingAttachmentRecords(
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
        in contextID: UUID,
        since: Date
    ) async throws -> [UUID] {
        let messages = try await KeepTalkingContextMessage.query(on: kt.database)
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
        _ kt: any KeepTalkingBlobExchangeContext,
        _ envelope: KeepTalkingBlobTransferEnvelope
    ) async {
        guard envelope.sender != kt.node else { return }
        if let recipient = envelope.recipient, recipient != kt.node { return }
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
            case .pull(let item, let offset, let count):
                kt.trackBackgroundTask { [weak client = kt] in
                    guard !Task.isCancelled, let client else { return }
                    await servePull(
                        client,
                        item,
                        offset: offset,
                        count: count,
                        to: envelope.sender,
                        in: envelope.context
                    )
                }
            case .unavailable(.attachment(let blobID)):
                guard await kt.blobPulls.isPulling(blobID, from: envelope.sender) else {
                    return
                }
                await kt.blobPulls.finish(blobID)
        }
    }

    private static func offerHeldBlobs(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ items: [KeepTalkingBlobTransferEnvelope.Item],
        to requester: UUID,
        in contextID: UUID
    ) async {
        var offered: [KeepTalkingBlobTransferEnvelope.Offered] = []
        for case .attachment(let blobID) in items {
            guard (try? await isBlobReady(blobID: blobID)(kt)) == true,
                let record = try? await blobRecord(for: blobID)(kt)
            else { continue }
            offered.append(
                .init(
                    item: .attachment(blobID: blobID),
                    byteCount: record.byteCount,
                    mimeType: record.mimeType,
                    pathExtension: blobPathExtension(from: record.relativePath)
                )
            )
        }
        guard !offered.isEmpty else { return }
        try? sendEnvelope(
            KeepTalkingBlobTransferEnvelope(
                context: contextID,
                sender: kt.node,
                recipient: requester,
                step: .offer(offered)
            )
        )(kt)
    }

    private static func pullOffered(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ offered: [KeepTalkingBlobTransferEnvelope.Offered],
        from holder: UUID,
        in contextID: UUID
    ) async {
        for offer in offered {
            guard case .attachment(let blobID) = offer.item,
                (try? await isBlobReady(blobID: blobID)(kt)) == false
            else { continue }
            guard offer.byteCount > 0 else {
                do {
                    try await storeReceivedBlob(kt, blobID, offer: offer)
                } catch {
                    kt.debug("blob store failed blob=\(blobID) error=\(error.localizedDescription)")
                }
                continue
            }
            guard await kt.blobPulls.recentlyStalled(blobID, on: holder) else {
                await beginPull(kt, blobID, offer: offer, from: holder, in: contextID)
                continue
            }
            kt.trackBackgroundTask { [weak client = kt] in
                try? await Task.sleep(for: stalledHolderGrace)
                guard !Task.isCancelled, let kt = client else { return }
                await beginPull(kt, blobID, offer: offer, from: holder, in: contextID)
            }
        }
    }

    private static func beginPull(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ blobID: String,
        offer: KeepTalkingBlobTransferEnvelope.Offered,
        from holder: UUID,
        in contextID: UUID
    ) async {
        let chunkSize = KeepTalkingAttachmentPulls.chunkSize
        let partial = partialByteCount(kt, blobID: blobID)
        let resumable = partial < offer.byteCount && partial % chunkSize == 0
        let received = resumable ? partial / chunkSize : 0
        guard
            let window = await kt.blobPulls.begin(
                blobID,
                info: offer,
                from: holder,
                total: KeepTalkingAttachmentPulls.chunkCount(offer.byteCount),
                received: received
            )
        else { return }
        if received == 0 { try? kt.blobStore.removePartial(blobID: blobID) }
        requestBlobWindow(kt, offer.item, window, from: holder, in: contextID)
        watchBlobPull(kt, blobID, item: offer.item, from: holder, in: contextID)
    }

    private static func requestBlobWindow(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ item: KeepTalkingBlobTransferEnvelope.Item,
        _ window: KeepTalkingAttachmentPulls.Window,
        from holder: UUID,
        in contextID: UUID
    ) {
        do {
            try sendEnvelope(
                KeepTalkingBlobTransferEnvelope(
                    context: contextID,
                    sender: kt.node,
                    recipient: holder,
                    step: .pull(item, offset: window.first * KeepTalkingAttachmentPulls.chunkSize, count: window.count)
                )
            )(kt)
        } catch {
            kt.debug("blob pull failed item=\(item) error=\(error.localizedDescription)")
        }
    }

    private static func watchBlobPull(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ blobID: String,
        item: KeepTalkingBlobTransferEnvelope.Item,
        from holder: UUID,
        in contextID: UUID
    ) {
        kt.trackBackgroundTask { [weak client = kt] in
            while !Task.isCancelled {
                try? await Task.sleep(for: blobStallCheck)
                guard let kt = client else { return }
                switch await kt.blobPulls.checkStall(blobID, from: holder) {
                    case nil:
                        return
                    case .gaveUp?:
                        kt.debug("blob pull gave up blob=\(blobID) holder=\(holder.uuidString.prefix(8))")
                        try? await announceWantedBlobs([blobID], in: contextID)(kt)
                        return
                    case .moving?:
                        continue
                    case .retry(let window)?:
                        requestBlobWindow(kt, item, window, from: holder, in: contextID)
                }
            }
        }
    }

    static func partialByteCount(_ kt: any KeepTalkingBlobExchangeContext, blobID: String) -> Int {
        guard let url = try? kt.blobStore.partialFileURL(for: blobID),
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return 0 }

        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    private static func servePull(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ item: KeepTalkingBlobTransferEnvelope.Item,
        offset: Int,
        count: Int,
        to requester: UUID,
        in contextID: UUID
    ) async {
        guard case .attachment(let blobID) = item else { return }
        guard (try? await isBlobReady(blobID: blobID)(kt)) == true,
            let record = try? await blobRecord(for: blobID)(kt),
            let relativePath = record.relativePath
        else {
            try? sendEnvelope(
                KeepTalkingBlobTransferEnvelope(
                    context: contextID,
                    sender: kt.node,
                    recipient: requester,
                    step: .unavailable(item)
                )
            )(kt)
            return
        }
        do {
            let handle = try FileHandle(forReadingFrom: kt.blobStore.fileURL(forRelativePath: relativePath))
            defer { try? handle.close() }
            let first = max(offset, 0)
            try handle.seek(toOffset: UInt64(first))
            for index in 0..<min(max(count, 0), maxBlobChunksPerPull) {
                guard let data = try handle.read(upToCount: KeepTalkingAttachmentPulls.chunkSize), !data.isEmpty
                else { return }
                try sendEnvelope(
                    KeepTalkingBlobChunkEnvelope(
                        context: contextID,
                        sender: kt.node,
                        recipient: requester,
                        item: item,
                        offset: first + index * KeepTalkingAttachmentPulls.chunkSize,
                        data: data
                    )
                )(kt)
            }
        } catch {
            kt.debug(
                "blob serve failed item=\(item) to=\(requester.uuidString.prefix(8)) error=\(error.localizedDescription)"
            )
        }
    }

    @KeepTalkingOperation
    private static func handleBlobChunk(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ chunk: KeepTalkingBlobChunkEnvelope
    ) async {
        try? await kt.blobChunkGate.run(for: kt.node) { await storeBlobChunk(kt, chunk) }
    }

    private static func storeBlobChunk(
        _ kt: any KeepTalkingBlobExchangeContext,
        _ chunk: KeepTalkingBlobChunkEnvelope
    ) async {
        guard chunk.sender != kt.node, chunk.recipient == kt.node,
            case .attachment(let blobID) = chunk.item
        else { return }
        let chunkSize = KeepTalkingAttachmentPulls.chunkSize
        guard chunk.offset >= 0, chunk.offset % chunkSize == 0,
            let offer = await kt.blobPulls.info(blobID, from: chunk.sender),
            chunk.data.count == KeepTalkingAttachmentPulls.chunkLength(chunk.offset / chunkSize, of: offer.byteCount)
        else { return }
        let store = kt.blobStore
        let receipt: KeepTalkingAttachmentPulls.Receipt?
        do {
            receipt = try await kt.blobPulls.receive(
                blobID,
                index: chunk.offset / chunkSize,
                data: chunk.data,
                from: chunk.sender
            ) { _, data in
                try store.appendPartial(data: data, blobID: blobID)
            }
        } catch {
            kt.debug("blob receive failed blob=\(blobID) error=\(error.localizedDescription)")
            return
        }
        guard let receipt else { return }
        do {
            guard !receipt.isComplete else {
                try await storeReceivedBlob(kt, blobID, offer: receipt.info)
                return
            }
            let byteCount = receipt.info.byteCount
            let received = min(receipt.received * chunkSize, byteCount)
            let previous = min(receipt.previous * chunkSize, byteCount)
            try await upsertBlobRecord(
                blobID: blobID,
                relativePath: nil,
                availability: .partial,
                mimeType: receipt.info.mimeType ?? "application/octet-stream",
                byteCount: byteCount,
                receivedBytes: received
            )(kt)
            let step = max(chunkSize, byteCount / 100)
            if previous == 0 || received / step != previous / step {
                kt.blobArrived(blobID, in: kt.contextID)
            }
            if let next = receipt.next {
                requestBlobWindow(kt, chunk.item, next, from: chunk.sender, in: chunk.context)
            }
        } catch {
            kt.debug("blob receive failed blob=\(blobID) error=\(error.localizedDescription)")
        }
    }
}
