import Foundation
import MCP

extension KeepTalkingTransferActuator {
    static let stageFileActionID = UUID(uuidString: "00000000-0000-0000-0000-0000005746E0")!

    @KeepTalkingOperation
    private static func sendFile(
        _ kt: KeepTalkingClientContext,
        fileURL: URL,
        filename: String,
        mimeType: String,
        to target: UUID,
        contextID: UUID,
        desiredHandle: UUID? = nil
    ) async throws -> UUID {
        if target == kt.config.node {
            #if os(macOS)
            guard
                let staged = await kt.stagedFileStore.stageLocalFile(
                    at: fileURL,
                    filename: filename,
                    callerNodeID: kt.config.node,
                    consumeOnUse: true
                )
            else { throw KeepTalkingOneTimeBlobError.sourceUnreadable(fileURL.path) }

            return staged.handle
            #else
            throw KeepTalkingOneTimeBlobError.sourceUnreadable(fileURL.path)
            #endif
        }

        let ref = try await sendOneTimeBlob(
            fileURL: fileURL,
            filename: filename,
            mimeType: mimeType,
            to: target
        )(kt)
        var arguments: [String: Value] = [:]
        if let desiredHandle {
            arguments["desired_handle"] = .string(desiredHandle.uuidString.lowercased())
        }
        let call = KeepTalkingActionCall(
            action: stageFileActionID,
            arguments: arguments,
            inputTransfers: [ref]
        )
        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: kt.config.node,
            targetNodeID: target,
            call: call
        )
        try await KeepTalkingActionsActuator.sendRemoteActionCallRequest(
            request,
            deliveryDescription: "stage-file"
        )(kt)
        let result = try await KeepTalkingActionsActuator.waitForActionCallResult(
            requestID: request.id,
            targetNodeID: target
        )(kt)
        guard !result.isError, let handle = parseStagedHandle(result.content) else {
            throw KeepTalkingOneTimeBlobError.transferTimedOut(ref.transferID)
        }

        return handle
    }

    @KeepTalkingOperation
    private static func relayLocalStagedInputs(
        _ kt: KeepTalkingClientContext,
        _ call: KeepTalkingActionCall,
        to target: UUID,
        contextID: UUID
    ) async {
        guard let handles = call.inputHandles, !handles.isEmpty else { return }
        for handle in handles {
            guard
                let staged = await kt.stagedFileStore.file(
                    handle: handle,
                    callerNodeID: kt.config.node
                )
            else { continue }
            let mime = MIMEType.inferredMIMEType(
                forFileAt: staged.url,
                filename: staged.filename
            )
            do {
                _ = try await sendFile(
                    fileURL: staged.url,
                    filename: staged.filename,
                    mimeType: mime,
                    to: target,
                    contextID: contextID,
                    desiredHandle: handle
                )(kt)
                kt.onLog?(
                    "[io/staged-input] relayed handle=\(handle.uuidString.prefix(8)) "
                        + "→ target=\(target.uuidString.prefix(8)) (\(staged.byteCount) bytes)"
                )
            } catch {
                kt.onLog?(
                    "[io/staged-input] FAILED relay handle=\(handle.uuidString.prefix(8)) "
                        + "→ target=\(target.uuidString.prefix(8)): \(error.localizedDescription)"
                )
            }
        }
    }

    #if os(macOS)
    @KeepTalkingOperation
    private static func handleStageFilePreflight(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest
    ) async -> KeepTalkingActionCallResult {
        func failure(_ message: String) -> KeepTalkingActionCallResult {
            KeepTalkingActionCallResult(
                requestID: request.id,
                contextID: request.contextID,
                callerNodeID: request.callerNodeID,
                targetNodeID: request.targetNodeID,
                actionID: stageFileActionID,
                content: [],
                isError: true,
                errorMessage: message
            )
        }

        let trusted =
            (try? await KeepTalkingActionsActuator.preferredTrustedRelation(
                from: kt.config.node,
                to: request.callerNodeID
            )(kt.database)) ?? nil
        guard trusted != nil else {
            return failure("Caller is not trusted to stage files.")
        }
        guard let ref = request.call.inputTransfers?.first else {
            return failure("stage-file requires a streamed file.")
        }

        let desiredHandle = request.call.arguments["desired_handle"]?.stringValue
            .flatMap { UUID(uuidString: $0) }

        guard
            let (mintedHandle, dir) = await kt.stagedFileStore.makeStagingDirectory(
                expectedBytes: ref.byteCount,
                callerNodeID: request.callerNodeID
            )
        else { return failure("stage-file rejected: staging quota exceeded.") }
        let handle = desiredHandle ?? mintedHandle
        do {
            let url = try await materializeOneTimeBlob(
                ref,
                from: request.callerNodeID,
                into: dir
            )(kt)
            await kt.stagedFileStore.register(
                handle: handle,
                url: url,
                callerNodeID: request.callerNodeID,
                filename: ref.filename,
                byteCount: ref.byteCount
            )
        } catch {
            try? FileManager.default.removeItem(at: dir)

            return failure("stage-file transfer failed: \(error.localizedDescription)")
        }

        return KeepTalkingActionCallResult(
            requestID: request.id,
            contextID: request.contextID,
            callerNodeID: request.callerNodeID,
            targetNodeID: request.targetNodeID,
            actionID: stageFileActionID,
            content: [.text(text: handle.uuidString.lowercased(), annotations: nil, _meta: nil)],
            isError: false
        )
    }
    #endif

    private static func parseStagedHandle(_ content: [Tool.Content]) -> UUID? {
        for item in content {
            if case .text(let text, _, _) = item,
                let handle = UUID(
                    uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            {
                return handle
            }
        }
        return nil
    }
}
