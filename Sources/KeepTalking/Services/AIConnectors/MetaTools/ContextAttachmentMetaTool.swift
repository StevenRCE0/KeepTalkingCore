import AIProxy
import FluentKit
import Foundation

extension KeepTalkingOrchestrationActuator {
    @KeepTalkingOperation
    private static func renderContextAttachmentListingPayload(
        _ kt: KeepTalkingClientContext,
        context: KeepTalkingContext
    ) async throws -> String {
        let db = kt.localStore.database
        let contextID = try context.requireID()
        let attachments = try await contextAttachments(in: contextID)(db)
        let blobRecords = try await KeepTalkingTransferActuator.blobRecordsByBlobID(
            attachments.map(\.blobID)
        )(db)
        let aliasLookup = try await KeepTalkingNodesActuator.aliasLookup()(db)
        let rows = attachments.map { attachment in
            KTResourceManifest.contextAttachmentJSONObject(
                attachment,
                blobRecord: blobRecords[attachment.blobID],
                nodeAliasResolver: {
                    aliasLookup.alias(for: .node($0))
                }
            )
        }

        let transcriptRows = try await KeepTalkingVoiceActuator.voiceTranscriptSessionSummaries(
            in: contextID
        )(db)
        .map {
            KTResourceManifest.voiceTranscriptVirtualAttachmentJSON($0, aliasLookup: aliasLookup)
        }

        return jsonString([
            "ok": true,
            "context_id": contextID.uuidString.lowercased(),
            "count": rows.count + transcriptRows.count,
            "attachments": rows + transcriptRows,
        ])
    }

    @KeepTalkingOperation
    private static func executeResourceReadToolCall(
        _ kt: KeepTalkingClientContext,
        toolCallID: String,
        rawArguments: String,
        context: KeepTalkingContext
    ) async throws -> [AIMessage] {
        let functionName = resourceReadToolFunctionName
        let arguments = try decodeToolArguments(rawArguments)
        let attachmentIDText = (arguments["handle"] ?? arguments["attachment_id"])?
            .stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let modeText = arguments["mode"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let maxCharacters = min(
            max(
                arguments["max_characters"]?.intValue
                    ?? arguments["max_characters"]?.doubleValue.map(Int.init)
                    ?? 4_000,
                128
            ),
            12_000
        )

        guard let attachmentIDText, !attachmentIDText.isEmpty else {
            return [
                toolMessage(
                    payload: jsonString([
                        "ok": false,
                        "function_name": functionName,
                        "error": "missing_handle",
                    ]),
                    toolCallID: toolCallID
                )
            ]
        }
        guard let modeText,
            let mode = KeepTalkingIOManager.ReadMode(rawValue: modeText)
        else {
            return [
                toolMessage(
                    payload: jsonString([
                        "ok": false,
                        "function_name": functionName,
                        "handle": attachmentIDText,
                        "error": "invalid_mode",
                        "error_message":
                            "Mode must be one of metadata, preview_text, or native.",
                    ]),
                    toolCallID: toolCallID
                )
            ]
        }

        return try await KeepTalkingIOManager(client: kt.client).readContextResource(
            handleText: attachmentIDText,
            mode: mode,
            maxCharacters: maxCharacters,
            toolCallID: toolCallID,
            functionName: functionName,
            context: context
        )
    }

    @KeepTalkingOperation
    private static func executeContextAttachmentUpdateMetadataToolCall(
        _ kt: KeepTalkingClientContext,
        toolCallID: String,
        rawArguments: String,
        context: KeepTalkingContext
    ) async throws -> String {
        let db = kt.localStore.database
        let functionName = contextAttachmentUpdateMetadataToolFunctionName
        let arguments = try decodeToolArguments(rawArguments)

        guard
            let attachmentIDText = (arguments["handle"] ?? arguments["attachment_id"])?
                .stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !attachmentIDText.isEmpty,
            let contextID = context.id,
            let attachmentID = await KeepTalkingIOManager(client: kt.client)
                .resolveResourceHandle(attachmentIDText, contextID: contextID).settledID
        else {
            return jsonString([
                "ok": false,
                "function_name": functionName,
                "error": "invalid_handle",
            ])
        }

        guard let attachment = try await contextAttachment(attachmentID, in: contextID)(db)
        else {
            return jsonString([
                "ok": false,
                "function_name": functionName,
                "attachment_id": attachmentIDText,
                "error": "attachment_not_found",
            ])
        }

        var metadata = attachment.metadata

        if let imageDescription = arguments["image_description"]?.stringValue {
            metadata.imageDescription =
                imageDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let textPreview = arguments["text_preview"]?.stringValue {
            metadata.textPreview =
                textPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let tagsValue = arguments["tags"] {
            if let tags = tagsValue.arrayValue?.compactMap(\.stringValue) {
                metadata.tags = tags
            }
        }

        attachment.metadata = metadata
        try await attachment.save(on: db)

        return jsonString([
            "ok": true,
            "function_name": functionName,
            "attachment_id": attachmentIDText,
            "metadata": KTResourceManifest.attachmentMetadataJSONObject(metadata),
        ])
    }

    @KeepTalkingOperation(.public)
    private static func contextAttachments(
        _ database: any Database,
        in contextID: UUID
    ) async throws -> [KeepTalkingContextAttachment] {
        return try await KeepTalkingContextAttachment.query(on: database)
            .filter(\.$context.$id, .equal, contextID)
            .sort(\.$createdAt, .ascending)
            .sort(\.$sortIndex, .ascending)
            .all()
    }

    @KeepTalkingOperation(.public)
    private static func contextAttachment(
        _ database: any Database,
        _ attachmentID: UUID,
        in contextID: UUID
    ) async throws -> KeepTalkingContextAttachment? {
        return try await KeepTalkingContextAttachment.query(on: database)
            .filter(\.$context.$id, .equal, contextID)
            .filter(\.$id, .equal, attachmentID)
            .first()
    }
}
