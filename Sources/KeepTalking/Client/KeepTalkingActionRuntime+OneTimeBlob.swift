import Foundation

extension KeepTalkingActionRuntime {
    static let oneTimeBlobWindow = 4
    static let oneTimeBlobMaxServe = 16
    static let oneTimeBlobStallCheck: Duration = .seconds(2)
    static let oneTimeBlobMaxStalls = 5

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
        guard
            let window = await oneTimeBlobAssembler.beginPull(
                ref.transferID,
                from: holder,
                chunkCount: KeepTalkingOneTimeBlobCrypto.chunkCount(byteCount: ref.byteCount),
                window: Self.oneTimeBlobWindow
            )
        else { return }
        await requestOneTimeBlob(ref.transferID, window, from: holder)
        Task { [self] in await watchOneTimeBlob(ref.transferID, from: holder) }
    }

    func oneTimeBlobUnavailable(_ transferID: UUID, from holder: UUID) async {
        guard await oneTimeBlobAssembler.isPulling(transferID, from: holder) else { return }
        await oneTimeBlobAssembler.pullFailed(transferID, error: KeepTalkingOneTimeBlobError.unavailable(transferID))
    }

    func receiveOneTimeBlobChunk(_ chunk: KeepTalkingOneTimeBlobChunk, from holder: UUID) async {
        guard
            let window = await oneTimeBlobAssembler.appendChunk(
                transferID: chunk.transferID,
                chunkIndex: chunk.index,
                payload: chunk.data,
                from: holder
            )
        else { return }
        await requestOneTimeBlob(chunk.transferID, window, from: holder)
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
        _ window: KeepTalkingOneTimeBlobWindow,
        from holder: UUID
    ) async {
        do {
            try requireDirect().send(
                KeepTalkingOneTimeBlobEnvelope.pull(
                    transferID: transferID, fromChunk: window.fromChunk, count: window.count),
                to: holder
            )
        } catch KeepTalkingClientError.directChannelUnavailable {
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
        var received = 0
        var stalls = 0
        while true {
            try? await Task.sleep(for: Self.oneTimeBlobStallCheck)
            guard let now = await oneTimeBlobAssembler.receivedCount(transferID, from: holder) else { return }
            if now > received {
                received = now
                stalls = 0
                continue
            }
            stalls += 1
            guard stalls <= Self.oneTimeBlobMaxStalls else {
                await oneTimeBlobAssembler.pullFailed(
                    transferID,
                    error: KeepTalkingOneTimeBlobError.transferFailed(transferID, "no chunks arrived")
                )
                return
            }
            guard let window = await oneTimeBlobAssembler.resumeWindow(transferID, from: holder) else { return }
            await requestOneTimeBlob(transferID, window, from: holder)
        }
    }
}
