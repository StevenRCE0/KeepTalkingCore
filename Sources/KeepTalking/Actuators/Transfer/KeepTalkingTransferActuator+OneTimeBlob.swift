import Foundation
import MCP

extension KeepTalkingTransferActuator {
    // MARK: - Caller-side filesystem transfer plumbing

    static func withStagingResources(
        _ kt: KeepTalkingClientContext,
        for request: KeepTalkingActionCallRequest,
        operation: (KeepTalkingActionCallRequest) async throws -> KeepTalkingActionCallResult
    ) async throws -> KeepTalkingActionCallResult {
        await relayLocalStagedInputs(
            request.call,
            to: request.targetNodeID,
            contextID: request.contextID
        )(kt)
        var stagedRequest = request
        stagedRequest.call = try await preparingOutgoingFilesystemTransfers(
            request.call,
            recipient: request.targetNodeID
        )(kt)
        let result = try await operation(stagedRequest)

        return try await materializingStagedResources(
            kt,
            result,
            from: request.targetNodeID
        )
    }

    @KeepTalkingOperation
    private static func preparingOutgoingFilesystemTransfers(
        _ kt: KeepTalkingClientContext,
        _ call: KeepTalkingActionCall,
        recipient: UUID
    ) async throws -> KeepTalkingActionCall {
        let (op, args) = filesystemOpAndArguments(call)
        guard op == KeepTalkingFilesystemOperation.putFile.rawValue,
            case .string(let source)? = args["source"],
            !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return call }

        let sourceURL = URL(fileURLWithPath: (source as NSString).expandingTildeInPath)
        let mimeType = MIMEType.inferredMIMEType(
            forFileAt: sourceURL,
            filename: sourceURL.lastPathComponent
        )
        let ref = try await sendOneTimeBlob(
            fileURL: sourceURL,
            filename: sourceURL.lastPathComponent,
            mimeType: mimeType,
            to: recipient
        )(kt)
        var prepared = call
        prepared.inputTransfers = (prepared.inputTransfers ?? []) + [ref]

        return prepared
    }

    @KeepTalkingOperation
    private static func materializingIncomingFilesystemTransfers(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingActionCallResult,
        from senderNodeID: UUID,
        into directory: URL
    ) async throws -> KeepTalkingActionCallResult {
        guard let transfers = result.outputTransfers, !transfers.isEmpty else {
            return result
        }
        var augmented = result
        for ref in transfers {
            let url = try await materializeOneTimeBlob(
                ref,
                from: senderNodeID,
                into: directory
            )(kt)
            augmented.content.append(
                .text(
                    text: "Received \(ref.filename) (\(ref.byteCount) bytes) at \(url.path).",
                    annotations: nil,
                    _meta: nil
                )
            )
        }
        augmented.outputTransfers = nil

        return augmented
    }

    private static func materializingStagedResources(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingActionCallResult,
        from senderNodeID: UUID
    ) async throws -> KeepTalkingActionCallResult {
        guard let transfers = result.outputTransfers, !transfers.isEmpty else {
            return result
        }

        let producedOTBIDs = Set(
            (result.producedResources ?? []).compactMap {
                $0.kind == "otb" ? $0.resourceID : nil
            }
        )
        let producedTransfers = transfers.filter { producedOTBIDs.contains($0.transferID) }
        if !producedTransfers.isEmpty {
            await KeepTalkingIOManager(client: kt.client)
                .materializeProducedOTBOutputs(producedTransfers, from: senderNodeID)
        }

        let filesystemTransfers = transfers.filter { !producedOTBIDs.contains($0.transferID) }
        guard !filesystemTransfers.isEmpty else {
            var staged = result
            staged.outputTransfers = nil
            return staged
        }

        var filesystemResult = result
        filesystemResult.outputTransfers = filesystemTransfers
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(
                "kt-otb-recv-\(result.requestID.uuidString.lowercased())",
                isDirectory: true
            )
        return try await materializingIncomingFilesystemTransfers(
            filesystemResult,
            from: senderNodeID,
            into: directory
        )(kt)
    }

    static func filesystemOpAndArguments(
        _ call: KeepTalkingActionCall
    ) -> (op: String?, args: [String: Value]) {
        if case .string(let tool)? = call.arguments["tool"] {
            if let nested = call.arguments["arguments"]?.objectValue {
                return (tool, nested)
            }
            var passthrough = call.arguments
            passthrough.removeValue(forKey: "tool")
            return (tool, passthrough)
        }
        if case .string(let op)? = call.arguments["operation"] {
            return (op, call.arguments)
        }
        return (nil, call.arguments)
    }

    // MARK: - One-time blob lifecycle

    static func pruneStaleOneTimeBlobTempDirsOnce() {
        _ = pruneOnce
    }

    private static let pruneOnce: Void = {
        pruneStaleOneTimeBlobTempDirs()
    }()

    static func pruneStaleOneTimeBlobTempDirs() {
        let fileManager = FileManager.default
        let tempBase = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let prefixes = [
            "kt-otb-recv-", "kt-otb-fsin-", "kt-otb-skillin-", "kt-otb-inbound", "kt-otb-outbox",
            "kt-attach-", "kt-staged-files",
        ]
        guard let entries = try? fileManager.contentsOfDirectory(atPath: tempBase.path)
        else { return }
        for name in entries where prefixes.contains(where: { name.hasPrefix($0) }) {
            try? fileManager.removeItem(at: tempBase.appendingPathComponent(name))
        }
    }

    @KeepTalkingOperation
    private static func sendOneTimeBlob(
        _ kt: KeepTalkingClientContext,
        fileURL: URL,
        filename: String,
        mimeType: String,
        to recipientNodeID: UUID
    ) async throws -> KeepTalkingOneTimeBlobRef {
        let key = KeepTalkingOneTimeBlobCrypto.generateKey()
        let sealedKey = try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
            KeepTalkingOneTimeBlobCrypto.keyData(key),
            recipientNodeID: recipientNodeID,
            purpose: "otb-key"
        )(kt)
        let (transferID, byteCount) = try await kt.oneTimeBlobOutbox.hold(
            fileURL: fileURL,
            key: key,
            recipient: recipientNodeID,
            mimeType: mimeType
        )

        return KeepTalkingOneTimeBlobRef(
            transferID: transferID,
            filename: filename,
            mimeType: mimeType,
            byteCount: byteCount,
            sealedKey: sealedKey
        )
    }

    @KeepTalkingOperation
    private static func prefetchOneTimeBlobs(
        _ kt: KeepTalkingClientContext,
        for request: KeepTalkingActionCallRequest
    ) {
        guard request.targetNodeID == kt.config.node, request.callerNodeID != kt.config.node else { return }
        kt.runtime.prefetchOneTimeBlobs(request.call.inputTransfers ?? [], from: request.callerNodeID)
    }

    @KeepTalkingOperation
    private static func materializeOneTimeBlob(
        _ kt: KeepTalkingClientContext,
        _ ref: KeepTalkingOneTimeBlobRef,
        from senderNodeID: UUID,
        into directory: URL,
        timeout: TimeInterval = 60
    ) async throws -> URL {
        let assembler = kt.oneTimeBlobAssembler
        let deadline = Date().addingTimeInterval(timeout)
        var retries = 2
        while true {
            await kt.runtime.pullOneTimeBlob(ref, from: senderNodeID)
            do {
                try await awaitOneTimeBlob(ref.transferID, on: assembler, until: deadline)
                break
            } catch KeepTalkingOneTimeBlobError.transferFailed where retries > 0 {
                retries -= 1
            } catch {
                await assembler.discard(transferID: ref.transferID, error: error)
                throw error
            }
        }
        defer { Task { [assembler] in await assembler.discard(transferID: ref.transferID) } }

        let keyData = try await KeepTalkingCryptoActuator.decryptAsymmetricPayload(
            ref.sealedKey,
            expectedSenderNodeID: senderNodeID,
            purpose: "otb-key"
        )(kt)
        let key = KeepTalkingOneTimeBlobCrypto.key(from: keyData)
        let chunks = try await assembler.orderedCiphertextChunks(transferID: ref.transferID)

        let safeName = (ref.filename as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeName.isEmpty, safeName != ".", safeName != "..",
            !safeName.contains("/")
        else {
            throw KeepTalkingOneTimeBlobError.materializationFailed(
                "OTB rejected unsafe filename '\(ref.filename)'."
            )
        }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let destination = directory.appendingPathComponent(safeName, isDirectory: false)

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writeHandle = try FileHandle(forWritingTo: destination)
        defer { try? writeHandle.close() }
        var written = 0
        for chunk in chunks {
            let plaintext: Data
            do {
                plaintext = try KeepTalkingOneTimeBlobCrypto.openChunk(
                    chunk.data,
                    key: key,
                    aad: KeepTalkingOneTimeBlobCrypto.chunkAAD(
                        transferID: ref.transferID,
                        chunkIndex: chunk.index
                    )
                )
            } catch {
                throw KeepTalkingOneTimeBlobError.materializationFailed(
                    "OTB chunk \(chunk.index) failed to decrypt (wrong key or corrupt data)."
                )
            }
            try writeHandle.write(contentsOf: plaintext)
            written += plaintext.count
        }
        guard written == ref.byteCount else {
            throw KeepTalkingOneTimeBlobError.materializationFailed(
                "OTB transfer incomplete: decrypted \(written) of \(ref.byteCount) bytes."
            )
        }

        return destination
    }

    private static func awaitOneTimeBlob(
        _ transferID: UUID,
        on assembler: KeepTalkingOneTimeBlobAssembler,
        until deadline: Date
    ) async throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw KeepTalkingOneTimeBlobError.transferTimedOut(transferID) }
        let completed: Bool = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await assembler.awaitCompletion(transferID: transferID)
                return true
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                return false
            }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        guard completed else { throw KeepTalkingOneTimeBlobError.transferTimedOut(transferID) }
    }
}
