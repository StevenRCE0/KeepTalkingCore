import Foundation
import NIOConcurrencyHelpers

extension KeepTalkingActionRuntime {
    static let oneTimeBlobMaxServe = 16
    static let oneTimeBlobStallCheck: Duration = .seconds(2)
    static let oneTimeBlobChunkLimit = KeepTalkingOneTimeBlobCrypto.plaintextChunkSize + 64

    public func oneTimeBlobPullStats() async -> KeepTalkingBlobPullStats {
        await oneTimeBlobPulls.stats
    }

    func prefetchOneTimeBlobs(_ refs: [KeepTalkingOneTimeBlobRef], from holder: UUID) {
        guard !refs.isEmpty else { return }
        Task { [self] in
            for ref in refs {
                guard !Task.isCancelled else { return }
                await pullOneTimeBlob(ref, from: holder)
            }
        }
    }

    func pullOneTimeBlob(_ ref: KeepTalkingOneTimeBlobRef, from holder: UUID) async {
        let total = KeepTalkingOneTimeBlobCrypto.chunkCount(byteCount: ref.byteCount)
        guard
            let stored = await oneTimeBlobAssembler.prepare(ref.transferID, chunkCount: total),
            let window = await oneTimeBlobPulls.begin(
                ref.transferID,
                info: (),
                from: holder,
                total: total,
                received: stored
            )
        else { return }
        await requestOneTimeBlob(ref.transferID, window, from: holder)
        Task { [self] in await watchOneTimeBlob(ref.transferID, from: holder) }
    }

    func oneTimeBlobUnavailable(_ transferID: UUID, from holder: UUID) async {
        guard await oneTimeBlobPulls.isPulling(transferID, from: holder) else { return }
        await oneTimeBlobPulls.finish(transferID)
        await oneTimeBlobAssembler.pullFailed(transferID, error: KeepTalkingOneTimeBlobError.unavailable(transferID))
    }

    func receiveOneTimeBlobChunk(_ chunk: KeepTalkingOneTimeBlobChunk, from holder: UUID) async {
        guard chunk.data.count <= Self.oneTimeBlobChunkLimit else { return }
        let delivered = NIOLockedValueBox<[(index: Int, data: Data)]>([])
        guard
            let receipt = try? await oneTimeBlobPulls.receive(
                chunk.transferID,
                index: chunk.index,
                data: chunk.data,
                from: holder,
                deliver: { index, data in delivered.withLockedValue { $0.append((index, data)) } }
            )
        else { return }
        await oneTimeBlobAssembler.store(chunk.transferID, delivered.withLockedValue { $0 })
        if let next = receipt.next {
            await requestOneTimeBlob(chunk.transferID, next, from: holder)
        }
    }

    func serveOneTimeBlob(
        _ transferID: UUID,
        fromChunk: Int,
        count: Int,
        to requester: UUID,
        over direct: any KeepTalkingDirectChannel
    ) async throws {
        guard let entry = await oneTimeBlobOutbox.entry(for: transferID, requester: requester) else {
            throw KeepTalkingOneTimeBlobError.unavailable(transferID)
        }
        let chunkSize = KeepTalkingOneTimeBlobCrypto.plaintextChunkSize
        let first = max(fromChunk, 0)
        let handle = try FileHandle(forReadingFrom: entry.fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(first * chunkSize))
        for index in first..<(first + min(max(count, 0), Self.oneTimeBlobMaxServe)) {
            guard let plaintext = try handle.read(upToCount: chunkSize), !plaintext.isEmpty else { return }
            let sealed = try KeepTalkingOneTimeBlobCrypto.sealChunk(
                plaintext,
                key: entry.key,
                aad: KeepTalkingOneTimeBlobCrypto.chunkAAD(transferID: transferID, chunkIndex: index)
            )
            try direct.send(
                KeepTalkingOneTimeBlobChunk(transferID: transferID, index: index, data: sealed), to: requester)
        }
    }

    private func requestOneTimeBlob(
        _ transferID: UUID,
        _ window: KeepTalkingOneTimeBlobPulls.Window,
        from holder: UUID
    ) async {
        do {
            try requireDirect().send(
                KeepTalkingOneTimeBlobEnvelope.pull(
                    transferID: transferID, fromChunk: window.first, count: window.count),
                to: holder
            )
        } catch KeepTalkingClientError.directChannelUnavailable {
            await oneTimeBlobPulls.finish(transferID)
            await oneTimeBlobAssembler.pullFailed(
                transferID,
                error: KeepTalkingOneTimeBlobError.transferFailed(
                    transferID,
                    KeepTalkingClientError.directChannelUnavailable.localizedDescription
                )
            )
        } catch {}
    }

    private func watchOneTimeBlob(_ transferID: UUID, from holder: UUID) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.oneTimeBlobStallCheck)
            switch await oneTimeBlobPulls.checkStall(transferID, from: holder) {
                case nil:
                    return
                case .moving?:
                    continue
                case .retry(let window)?:
                    await requestOneTimeBlob(transferID, window, from: holder)
                case .gaveUp?:
                    await oneTimeBlobAssembler.pullFailed(
                        transferID,
                        error: KeepTalkingOneTimeBlobError.transferFailed(transferID, "no chunks arrived")
                    )
                    return
            }
        }
    }
}
