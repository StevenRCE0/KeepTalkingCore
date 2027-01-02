import AIProxy
import FluentKit
import Foundation
import MCP

extension KeepTalkingOrchestrationActuator {
    static func shouldAllowAutomaticToolUse(
        prompt: String,
        hasCurrentPromptAttachments: Bool
    ) -> Bool {
        guard hasCurrentPromptAttachments else {
            return true
        }

        let normalizedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedPrompt.isEmpty else {
            return false
        }

        let explicitToolHints = [
            "use tool",
            "use tools",
            "call tool",
            "call tools",
            "run tool",
            "run tools",
            "use action",
            "run action",
            "search the web",
            "web search",
            "browse",
            "look up",
            "google",
            "available actions",
            "kt_list_",
            "kt_get_",
            "context attachment",
            "context file",
            "previous attachment",
            "previous file",
            "earlier attachment",
            "earlier file",
            "other attachment",
            "other file",
            "last attachment",
            "last file",
            "shared earlier",
            "sent earlier",
            "uploaded earlier",
            "from before",
        ]

        return explicitToolHints.contains(where: normalizedPrompt.contains)
    }

    static func publishedToolName(
        for toolCall: AIToolCall,
        runtimeCatalog: KeepTalkingActionRuntimeCatalog,
        skillNameByActionID: [UUID: String],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        let name = toolCall.name
        if name == markTurningPointToolFunctionName
            || name == markChitterChatterToolFunctionName
            || name == contextAttachmentUpdateMetadataToolFunctionName
            || name == ktSkillMetainfoToolFunctionName
            || name == pluginResourcesToolFunctionName
        {
            return ""
        }
        if name == runActionToolFunctionName {
            if let stub = calledAction(in: toolCall, of: runtimeCatalog) {
                return friendlyToolCallPhrase(
                    toolName: stub.name,
                    ownerNodeID: stub.ownerNodeID,
                    actionID: stub.actionID,
                    supportsWakeAssist: stub.supportsWakeAssist,
                    nodeAliasResolver: {
                        aliasLookup.alias(for: .node($0))
                    }
                )
            }
            return "calling action"
        }
        return toolNameForChatText(
            toolCall,
            routesByFunctionName: runtimeCatalog.routesByFunctionName,
            skillNameByActionID: skillNameByActionID,
            nodeAliasResolver: {
                aliasLookup.alias(for: .node($0))
            }
        )
    }

    private static func calledAction(
        in toolCall: AIToolCall,
        of runtimeCatalog: KeepTalkingActionRuntimeCatalog
    ) -> KeepTalkingActionStub? {
        let args = (try? decodeToolArguments(toolCall.argumentsJSON)) ?? [:]
        guard let token = args["action_id"]?.stringValue else { return nil }
        let stubs = runtimeCatalog.actionStubs
        return switch UUIDFriendlyName.resolve(token, among: stubs.map(\.actionID)) {
            case .resolved(let id), .corrected(let id, _, _): stubs.first { $0.actionID == id }
            case .ambiguous, .unknown: nil
        }
    }

    static func publishedToolHint(
        for toolCall: AIToolCall,
        stage: AIStage,
        runtimeCatalog: KeepTalkingActionRuntimeCatalog
    ) -> AIOrchestrator.ToolHintContext? {
        let name = toolCall.name
        if name == markTurningPointToolFunctionName || name == markChitterChatterToolFunctionName {
            return nil
        }

        if name == runActionToolFunctionName {
            let args = (try? decodeToolArguments(toolCall.argumentsJSON)) ?? [:]
            let stub = calledAction(in: toolCall, of: runtimeCatalog)

            let reservedKeys: Set<String> = ["action_id", "node_id"]
            var params: [String: String] = [:]
            for (key, value) in args where !reservedKeys.contains(key) {
                params[key] = value.stringValue ?? value.description
            }

            return .init(
                hint: .inspecting,
                targetNodeID: stub?.ownerNodeID,
                actionID: stub?.actionID,
                actionName: stub?.name,
                parameters: params.isEmpty ? nil : params
            )
        }

        if name == ktSkillMetainfoToolFunctionName
            || name == pluginResourcesToolFunctionName
            || name == contextAttachmentUpdateMetadataToolFunctionName
        {
            return nil
        }

        if stage == .planning {
            return .init(hint: .reasoning)
        }

        switch name {
            case searchThreadsToolFunctionName:
                let args = (try? decodeToolArguments(toolCall.argumentsJSON)) ?? [:]
                let query =
                    args["query"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let topK = args["top_k"]?.intValue
                var params: [String: String] = [:]
                if !query.isEmpty { params["query"] = query }
                if let topK { params["top_k"] = String(topK) }
                return .init(
                    hint: .thinkingBack,
                    actionName: query.isEmpty ? nil : String(query.prefix(80)),
                    parameters: params.isEmpty ? nil : params
                )
            case webSearchFunctionName:
                let args = (try? decodeToolArguments(toolCall.argumentsJSON)) ?? [:]
                let query =
                    args["query"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .init(
                    hint: .searchingWeb,
                    actionName: query.isEmpty ? nil : String(query.prefix(80)),
                    parameters: query.isEmpty ? nil : ["query": query]
                )
            case webFetchFunctionName:
                let args = (try? decodeToolArguments(toolCall.argumentsJSON)) ?? [:]
                let url =
                    args["url"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .init(
                    hint: .readingWeb,
                    actionName: url.isEmpty ? nil : String(url.prefix(80)),
                    parameters: url.isEmpty ? nil : ["url": url]
                )
            case evaluateJSToolFunctionName:
                let args = (try? decodeToolArguments(toolCall.argumentsJSON)) ?? [:]
                let code =
                    args["code"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .init(
                    hint: .computing,
                    actionName: nil,
                    parameters: code.isEmpty ? nil : ["code": code]
                )
            default:
                return .init(hint: .toolUse)
        }
    }

    static let unreadableImagePlaceholder =
        "[An image was attached here, but the current model cannot read images.]"

    @KeepTalkingOperation
    private static func currentPromptUserMessage(
        _ kt: KeepTalkingClient,
        prompt: String,
        attachments: [KeepTalkingPreparedAttachment],
        includeAttachmentContents: Bool = true
    ) async throws -> AIMessage {
        guard !attachments.isEmpty else {
            return .user(prompt)
        }
        guard includeAttachmentContents else {
            let names = attachments.map { "'\($0.filename)' (\($0.mimeType))" }

            return .user(
                prompt
                    + "\n\n[Attached: \(names.joined(separator: ", ")). The current model cannot read attachments, so their contents were not included.]"
            )
        }

        var contentParts: [AIMessage.Part] = []
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            contentParts.append(.text(trimmedPrompt))
        }
        let blobRecords = try await KeepTalkingTransferActuator.blobRecordsByBlobID(
            attachments.map(\.blobID)
        )(kt.database)

        for attachment in attachments {
            guard
                attachment.byteCount <= maxAINativeSourceBytes(forMIMEType: attachment.mimeType)
            else {
                contentParts.append(
                    .text(
                        "Attachment '\(attachment.filename)' was omitted because it exceeds the native AI input budget."
                    )
                )
                continue
            }
            guard let blobRecord = blobRecords[attachment.blobID] else {
                throw KeepTalkingBlobStoreError.blobNotFound(attachment.blobID)
            }
            let data = try kt.blobStore.read(
                relativePath: blobRecord.relativePath,
                blobID: attachment.blobID
            )

            contentParts.append(
                contentsOf: attachmentContentParts(
                    filename: attachment.filename,
                    mimeType: attachment.mimeType,
                    data: data
                )
            )
        }

        if contentParts.isEmpty {
            return .user(prompt)
        }

        return .user(parts: contentParts)
    }

    static func attachmentContentParts(
        filename: String,
        mimeType: String,
        data: Data,
        leadText: String? = nil
    ) -> [AIMessage.Part] {
        if mimeType.hasPrefix("image/") {
            var parts: [AIMessage.Part] = []
            if let leadText = sanitizedAttachmentLeadText(leadText) {
                parts.append(.text(leadText))
            }
            if let inlined = inlinedImagePart(mimeType: mimeType, data: data) {
                parts.append(inlined.part)
            }
            return parts
        }

        let summary = attachmentTextFallback(
            filename: filename,
            mimeType: mimeType,
            data: data,
            leadText: leadText
        )
        return [.text(summary)]
    }

    static func inlinedImagePart(
        mimeType: String,
        data: Data,
        byteCap: Int? = nil
    ) -> (part: AIMessage.Part, mimeType: String)? {
        var target = KeepTalkingImageDownscaler.modelInputTarget
        if let byteCap { target.maxBytes = min(target.maxBytes ?? byteCap, byteCap) }
        guard
            let scaled = KeepTalkingImageDownscaler.fitted(data, mimeType: mimeType, target: target),
            let url = URL(
                string: "data:\(scaled.mimeType);base64,\(scaled.data.base64EncodedString())"
            )
        else { return nil }
        return (.imageURL(url), scaled.mimeType)
    }

    private static func attachmentTextFallback(
        filename: String,
        mimeType: String,
        data: Data,
        leadText: String?
    ) -> String {
        let header =
            sanitizedAttachmentLeadText(leadText)
            ?? "Attached file '\(filename)'."
        if let preview = attachmentTextPreview(
            filename: filename,
            mimeType: mimeType,
            data: data
        ) {
            return "\(header)\n\n\(preview)"
        }
        return
            "\(header)\n\nBinary file '\(filename)' (\(mimeType), \(data.count) bytes) was not inlined natively for API compatibility."
    }

    private static func attachmentTextPreview(
        filename: String,
        mimeType: String,
        data: Data
    ) -> String? {
        let pathExtension = URL(fileURLWithPath: filename).pathExtension.lowercased()
        let knownTextExtensions: Set<String> = [
            "c", "cpp", "css", "csv", "go", "h", "hpp", "html", "java",
            "js", "json", "log", "md", "mjs", "py", "sh", "sql",
            "svelte", "swift", "toml", "ts", "txt", "xml", "yaml",
            "yml",
        ]
        let isTextLike =
            mimeType.hasPrefix("text/")
            || mimeType == "application/json"
            || mimeType == "application/xml"
            || knownTextExtensions.contains(pathExtension)

        guard isTextLike else {
            return nil
        }

        let preview = String(decoding: data.prefix(4_000), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return preview.isEmpty ? nil : preview
    }

    private static func sanitizedAttachmentLeadText(_ leadText: String?) -> String? {
        let trimmed = leadText?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
