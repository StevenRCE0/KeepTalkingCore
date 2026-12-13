import FluentKit
import Foundation
import MCP

extension KeepTalkingActionsActuator {
    private static let actionCatalogResultTimeoutSeconds: TimeInterval = 15
    private static let actionCatalogSkillManifestMaxCharacters = 20_000
    private static let actionCatalogSkillFileMaxCharacters = 30_000

    private static var skillCatalogLoader: KeepTalkingSkillCatalogLoader {
        KeepTalkingSkillCatalogLoader(
            manifestPreviewMaxCharacters: actionCatalogSkillManifestMaxCharacters,
            filePreviewMaxCharacters: actionCatalogSkillFileMaxCharacters
        )
    }

    @KeepTalkingOperation
    private static func executeActionCatalogRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCatalogRequest,
        context: KeepTalkingContext?
    ) async -> KeepTalkingActionCatalogResult {

        do {
            let remoteNode = try await KeepTalkingNode.findOrCreate(
                request.callerNodeID,
                on: kt.localStore.database
            )

            let deduplicatedQueries = deduplicatedCatalogQueries(request.queries)
            var items: [KeepTalkingActionCatalogItemResult] = []
            items.reserveCapacity(deduplicatedQueries.count)

            for query in deduplicatedQueries {
                let item = await executeActionCatalogQuery(
                    kt,
                    query,
                    remoteNode: remoteNode,
                    context: context
                )
                items.append(item)
            }

            return KeepTalkingActionCatalogResult(
                requestID: request.id,
                contextID: request.contextID,
                callerNodeID: request.callerNodeID,
                targetNodeID: request.targetNodeID,
                items: items,
                isError: false
            )
        } catch {
            return KeepTalkingActionCatalogResult(
                requestID: request.id,
                contextID: request.contextID,
                callerNodeID: request.callerNodeID,
                targetNodeID: request.targetNodeID,
                items: [],
                isError: true,
                errorMessage: error.localizedDescription
            )
        }
    }

    @KeepTalkingOperation
    private static func answerDirectActionCatalogRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCatalogRequest
    ) async -> KeepTalkingActionCatalogResult {
        let context = try? await KeepTalkingContext.find(request.contextID, on: kt.database)

        return await executeActionCatalogRequest(request, context: context)(kt)
    }

    @KeepTalkingOperation
    private static func dispatchActionCatalogRequest(
        _ kt: KeepTalkingClientContext,
        targetNodeID: UUID,
        queries: [KeepTalkingActionCatalogQuery],
        context: KeepTalkingContext
    ) async throws -> KeepTalkingActionCatalogResult {
        let deliveryNodeID = try await KeepTalkingActionsActuator.deliveryNodeID(forRemoteOwnerNodeID: targetNodeID)(kt)
        let contextID = try context.requireID()
        guard deliveryNodeID != kt.config.node else {
            return await executeActionCatalogRequest(
                KeepTalkingActionCatalogRequest(
                    contextID: contextID,
                    callerNodeID: kt.config.node,
                    targetNodeID: deliveryNodeID,
                    queries: queries
                ),
                context: context
            )(kt)
        }

        return try await kt.runtime.requireDirect().requestActionCatalog(
            from: deliveryNodeID,
            queries: queries,
            contextID: contextID,
            timeout: .seconds(actionCatalogResultTimeoutSeconds)
        )
    }

    private static func deduplicatedCatalogQueries(
        _ queries: [KeepTalkingActionCatalogQuery]
    ) -> [KeepTalkingActionCatalogQuery] {
        var seen: Set<String> = []
        var result: [KeepTalkingActionCatalogQuery] = []
        result.reserveCapacity(queries.count)

        for query in queries {
            let argumentsKey: String
            let normalizedArguments =
                KeepTalkingSkillCatalogLoader.normalizedFileArguments(query.arguments)
            if query.kind == .skillFile,
                !normalizedArguments.isEmpty,
                let data = try? JSONEncoder().encode(normalizedArguments),
                let json = String(data: data, encoding: .utf8)
            {
                argumentsKey = json
            } else {
                argumentsKey = ""
            }

            let key = "\(query.actionID.uuidString.lowercased())::\(query.kind.rawValue)::\(argumentsKey)"
            if seen.contains(key) {
                continue
            }
            seen.insert(key)
            result.append(query)
        }

        return result
    }

    private static func executeActionCatalogQuery(
        _ kt: KeepTalkingClientContext,
        _ query: KeepTalkingActionCatalogQuery,
        remoteNode: KeepTalkingNode,
        context: KeepTalkingContext?
    ) async -> KeepTalkingActionCatalogItemResult {
        do {
            let action = try await resolveLocalActionForExecution(
                actionID: query.actionID
            )(kt)
            guard
                let grant = try await KeepTalkingActionsActuator.allowedActionScope(
                    node: remoteNode,
                    action: action,
                    context: context
                )(kt.database),
                !grant.isDenied
            else {
                throw KeepTalkingClientError.actionCallNotAuthorized(
                    action: query.actionID,
                    caller: try remoteNode.requireID(),
                    context: context?.id ?? kt.config.contextID
                )
            }

            switch query.kind {
                case .mcpTools:
                    guard case .mcpBundle = action.payload else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    try await preflightHTTPMCPAuthentication(action: action)(kt)
                    let tools = try await kt.mcpManager.listActionTools(action: action)
                    let allowedTools = grant.allowedNames(classWildcard: .callTool).map(Set.init)
                    let projectedTools = tools.compactMap { tool -> KeepTalkingActionCatalogMCPTool? in
                        if let allowedTools, !allowedTools.contains(tool.name) { return nil }
                        return KeepTalkingActionCatalogMCPTool(
                            name: tool.name,
                            description: tool.description,
                            inputSchema: tool.inputSchema
                        )
                    }
                    return KeepTalkingActionCatalogItemResult(
                        actionID: query.actionID,
                        kind: query.kind,
                        mcpTools: projectedTools,
                        isError: false
                    )

                case .pluginKind:
                    guard case .plugin(let bundle) = action.payload else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    #if os(macOS)
                    guard
                        let declaration = await kt.companionLink.catalogue.kind(
                            catalogID: bundle.catalogID,
                            kindName: bundle.kindName
                        )
                    else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    var projected = declaration
                    if let allowedTools = grant.allowedNames(classWildcard: .callTool).map(Set.init) {
                        projected.subTools = declaration.subTools?.filter {
                            allowedTools.contains($0.name)
                        }
                    }
                    let isAvailable = await kt.companionLink.catalogue.isConnected(
                        bundle.catalogID
                    )
                    return KeepTalkingActionCatalogItemResult(
                        actionID: query.actionID,
                        kind: query.kind,
                        pluginKind: KeepTalkingActionCatalogPluginKind(
                            declaration: projected,
                            isAvailable: isAvailable
                        ),
                        isError: false
                    )
                    #else
                    throw KeepTalkingClientError.unsupportedActionPayload
                    #endif

                case .skillMetadata:
                    guard case .skill(let bundle) = action.payload else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    let metadata = try buildSkillCatalogMetadata(bundle)
                    return KeepTalkingActionCatalogItemResult(
                        actionID: query.actionID,
                        kind: query.kind,
                        skillMetadata: metadata,
                        isError: false
                    )

                case .skillFile:
                    guard case .skill(let bundle) = action.payload else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    let filePayload = try buildSkillFileCatalogPayload(
                        bundle,
                        arguments: query.arguments
                    )
                    return KeepTalkingActionCatalogItemResult(
                        actionID: query.actionID,
                        kind: query.kind,
                        skillFile: filePayload,
                        isError: false
                    )

                case .filesystemTools:
                    guard case .filesystem(let bundle) = action.payload else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    let tools = await kt.filesystemActionManager.availableTools(
                        bundle: bundle,
                        scope: grant
                    )
                    return KeepTalkingActionCatalogItemResult(
                        actionID: query.actionID,
                        kind: query.kind,
                        filesystemTools: tools,
                        isError: false
                    )
            }
        } catch {
            return KeepTalkingActionCatalogItemResult(
                actionID: query.actionID,
                kind: query.kind,
                isError: true,
                errorMessage: error.localizedDescription
            )
        }
    }

    private static func buildSkillCatalogMetadata(
        _ bundle: KeepTalkingSkillBundle
    ) throws -> KeepTalkingActionCatalogSkillMetadata {
        try skillCatalogLoader.loadMetadata(bundle: bundle)
    }

    private static func buildSkillFileCatalogPayload(
        _ bundle: KeepTalkingSkillBundle,
        arguments: [String: Value]?
    ) throws -> KeepTalkingActionCatalogSkillFile {
        try skillCatalogLoader.loadFilePayload(
            bundle: bundle,
            arguments: arguments
        )
    }
}
