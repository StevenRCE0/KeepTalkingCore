//
//  KeepTalkingNodesActuator+Plugins.swift
//  KeepTalking
//

#if os(macOS)

import FluentKit
import Foundation
import MCP

/// Renders one `host.act` attachment into transcript form (resources design
/// doc §7.1 resolution).
enum KTPPActAttachmentRendering {
    static let textByteCap = KeepTalkingCompanionLink.maxActAttachmentBytes
    static let binaryByteCap = 64 * 1024
    static let imageByteCap = 5 * 1024 * 1024

    enum Rendered {
        /// A block appended to the system prompt's resources section.
        case textBlock(String)
        /// A lead line + image part carried as its own user message.
        case imageMessage(lead: String, part: AIMessage.Part)
    }

    static func render(handle: String, name: String, path: URL) -> Rendered {
        let header = "--- resource \(handle) \"\(name)\""
        guard let data = try? Data(contentsOf: path) else {
            return .textBlock("\(header) --- (unreadable; content unavailable)")
        }
        let mimeType = MIMEType.inferredMIMEType(forFileAt: path, filename: name)

        if mimeType.hasPrefix("image/") {
            if let inlined = KeepTalkingOrchestrationActuator.inlinedImagePart(
                mimeType: mimeType,
                data: data,
                byteCap: imageByteCap
            ) {
                return .imageMessage(
                    lead: "Resource \(handle) \"\(name)\" (\(inlined.mimeType)):",
                    part: inlined.part
                )
            }
            return .textBlock(
                "\(header) --- (image of \(data.count) bytes, too large to inline)"
            )
        }

        if let text = String(data: data, encoding: .utf8) {
            if data.count <= textByteCap {
                return .textBlock("\(header) ---\n\(text)")
            }
            let trimmed = String(decoding: data.prefix(textByteCap), as: UTF8.self)
            return .textBlock(
                "\(header) (first \(textByteCap) of \(data.count) bytes; truncated) ---\n"
                    + trimmed
            )
        }

        let slice = data.prefix(binaryByteCap)
        let suffix =
            data.count > binaryByteCap
            ? " (first \(binaryByteCap) of \(data.count) bytes; truncated)" : ""
        return .textBlock(
            "\(header) (\(mimeType), base64\(suffix)) ---\n\(slice.base64EncodedString())"
        )
    }
}

extension KeepTalkingNodesActuator {
    /// One bounded, tool-less ACT turn on THIS node's local connector.
    @KeepTalkingOperation
    private static func performPluginACTTurn(
        _ kt: KeepTalkingClientContext,
        _ request: KTPPActTurnRequest,
        boundTo call: KTPPActCallContext
    ) async throws -> KTPPActResult {
        let agent = try await KeepTalkingOrchestrationActuator.resolveAgentConfiguration(
            .init(contextID: call.contextID, purpose: .pluginACT(callerNodeID: call.callerNodeID))
        )(kt)
        let connector = agent.act.connector
        let model = agent.act.model

        var attachmentBlocks: [String] = []
        var imageMessages: [AIMessage] = []
        for attachment in request.attachments {
            switch KTPPActAttachmentRendering.render(
                handle: attachment.handle,
                name: attachment.name,
                path: attachment.path
            ) {
                case .textBlock(let block):
                    attachmentBlocks.append(block)
                case .imageMessage(let lead, let part):
                    imageMessages.append(.user(parts: [.text(lead), part]))
            }
        }

        var systemPrompt = """
            You are the ACT (Action-Calling-Turn) agent of the KeepTalking platform, \
            performing one bounded assist for a plugin that is executing a user-authorized \
            action call.

            Plugin: \(call.catalogName)
            Action kind: \(call.kindName)

            Complete the task below directly and concisely. Be factual; do not speculate, \
            do not ask questions, do not address anyone — your entire reply is consumed \
            programmatically by the plugin.

            Privacy and confidentiality: do not disclose, summarize, or infer the host \
            environment — local machine or system state, filesystem paths, connected \
            devices or nodes, credentials or configuration, or other ambient context. \
            Work only from the task and the resource content explicitly provided below.
            """
        if let extra = request.system?.trimmingCharacters(in: .whitespacesAndNewlines),
            !extra.isEmpty
        {
            systemPrompt += "\n\n\(extra)"
        }
        if !attachmentBlocks.isEmpty {
            systemPrompt +=
                "\n\nProvided resources:\n\(attachmentBlocks.joined(separator: "\n\n"))"
        }

        let turn = try await AdHocCompletion(connector: connector, model: model).run(
            instruction: systemPrompt,
            task: request.task,
            leadingMessages: imageMessages,
            maxOutputTokens: request.maxOutputTokens,
            responseFormat: request.expects == "json" ? .jsonObject : nil
        )
        kt.onLog?(
            "[plugin-act] catalog=\(call.catalogName) kind=\(call.kindName) "
                + "invocation=\(call.invocationID.prefix(8)) model=\(model) "
                + "chars=\(turn.text.count)"
        )

        return KTPPActResult(
            text: turn.text,
            thinking: turn.thinking,
            model: model,
            usage: nil
        )
    }

    @KeepTalkingOperation
    private static func refreshPluginInstanceDescriptorIfStale(
        _ kt: KeepTalkingClientContext,
        _ action: KeepTalkingAction
    ) async {
        guard case .plugin(let bundle) = action.payload,
            let kind = await kt.companionLink.catalogue.kind(
                catalogID: bundle.catalogID,
                kindName: bundle.kindName
            ),
            Set((kind.objects ?? []).map { "\($0.name)|\($0.direction)" })
                != Set(
                    (action.descriptor?.objects ?? []).map {
                        "\($0.name ?? "")|\($0.direction.rawValue)"
                    }
                )
                || KeepTalkingCompanionLink.descriptor(for: bundle, kind: kind).action?.description
                    != action.descriptor?.action?.description
        else { return }

        action.descriptor = KeepTalkingCompanionLink.descriptor(for: bundle, kind: kind)
        kt.onLog?(
            "[plugin] healed stale instance descriptor "
                + "action=\(action.id?.uuidString.lowercased().prefix(8) ?? "?") "
                + "kind=\(bundle.kindName) objects=\(kind.objects?.count ?? 0)"
        )
        do {
            try await action.save(on: kt.localStore.database)
        } catch {
            kt.onLog?(
                "[plugin] instance heal failed to persist: \(error.localizedDescription)"
            )
        }
    }

    @KeepTalkingOperation(.public)
    private static func setPluginCatalogACTConsent(
        _ kt: KeepTalkingClientContext,
        _ allowed: Bool,
        catalogID: UUID
    ) async throws {
        await kt.companionLink.catalogue.setAllowsACT(allowed, catalogID: catalogID)
    }

    @KeepTalkingOperation(.public)
    private static func pluginCatalogAllowsACT(
        _ kt: KeepTalkingClientContext,
        _ catalogID: UUID
    ) async throws -> Bool {
        await kt.companionLink.catalogue.allowsACT(catalogID)
    }

    // MARK: Catalogue

    @KeepTalkingOperation(.public)
    private static func pluginCatalogues(_ kt: KeepTalkingClientContext) async throws
        -> [KeepTalkingPluginCatalogueEntry]
    {
        await kt.companionLink.catalogue.catalogues()
    }

    @KeepTalkingOperation(.public)
    private static func availablePluginKinds(_ kt: KeepTalkingClientContext) async throws
        -> [KeepTalkingPluginActionKindSummary]
    {
        await kt.companionLink.catalogue.availableKinds()
    }

    @KeepTalkingOperation(.public)
    private static func pluginKindSummary(
        _ kt: KeepTalkingClientContext,
        catalogID: UUID,
        kindName: String
    ) async throws -> KeepTalkingPluginActionKindSummary? {
        await kt.companionLink.catalogue.summary(
            catalogID: catalogID,
            kindName: kindName
        )
    }

    @KeepTalkingOperation(.public)
    private static func pluginScopeOptions(
        _ kt: KeepTalkingClientContext,
        for kind: KeepTalkingPluginActionKindSummary,
        key: String,
        scope: [String: Value] = [:],
        query: String? = nil
    ) async throws -> [KTPPScopeOption] {
        try await kt.companionLink.scopeOptions(
            catalogID: kind.catalogID,
            kindName: kind.kindName,
            key: key,
            scope: scope,
            query: query,
            from: kt.config.node
        )
    }

    // MARK: Instantiation

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func instantiatePluginAction(
        _ kt: KeepTalkingClientContext,
        catalogID: UUID,
        kindName: String,
        name: String? = nil,
        scope: [String: Value]? = nil,
        node: KeepTalkingNode
    ) async throws -> KeepTalkingAction {
        let bundle = try await kt.companionLink.makeInstanceBundle(
            catalogID: catalogID,
            kindName: kindName,
            name: name,
            scope: scope
        )
        let summary = await kt.companionLink.catalogue.summary(
            catalogID: catalogID,
            kindName: kindName
        )
        let kind = await kt.companionLink.catalogue.kind(
            catalogID: catalogID,
            kindName: kindName
        )

        return try await KeepTalkingActionsActuator.registerAction(
            payload: .plugin(bundle),
            descriptor: KeepTalkingCompanionLink.descriptor(for: bundle, kind: kind),
            remoteAuthorisable: summary?.remoteAuthorisable ?? true,
            blockingAuthorisation: bundle.blockingAuthorisation,
            node: node
        )(kt.database)
    }

    @KeepTalkingOperation(.public)
    private static func updatePluginActionScope(
        _ kt: KeepTalkingClientContext,
        actionID: UUID,
        scope: [String: Value]?
    ) async throws {
        guard let action = try await KeepTalkingAction.find(actionID, on: kt.localStore.database)
        else {
            throw KeepTalkingClientError.missingAction
        }
        guard case .plugin(var bundle) = action.payload else {
            throw KTPPHostError.protocolViolation("action is not a Catalogue instance")
        }
        bundle.scope = scope
        action.payload = .plugin(bundle)
        try await action.save(on: kt.localStore.database)
    }

    @KeepTalkingOperation(.public)
    private static func removePluginAction(
        _ kt: KeepTalkingClientContext,
        actionID: UUID
    ) async throws {
        try await KeepTalkingActionsActuator.removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func forgetPluginCatalogue(
        _ kt: KeepTalkingClientContext,
        _ catalogID: UUID
    ) async throws {
        await kt.companionLink.catalogue.removeCatalog(catalogID)
    }
}

#endif
