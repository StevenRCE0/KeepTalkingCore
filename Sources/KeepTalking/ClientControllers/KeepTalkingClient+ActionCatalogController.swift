import FluentKit
import Foundation
import MCP

extension KeepTalkingClient {
    private static let actionCatalogResultTimeoutSeconds: TimeInterval = 15
    private static let actionCatalogSkillManifestMaxCharacters = 20_000
    private static let actionCatalogSkillFileMaxCharacters = 30_000

    private var skillCatalogLoader: KeepTalkingSkillCatalogLoader {
        KeepTalkingSkillCatalogLoader(
            manifestPreviewMaxCharacters: Self
                .actionCatalogSkillManifestMaxCharacters,
            filePreviewMaxCharacters: Self.actionCatalogSkillFileMaxCharacters
        )
    }

    func executeActionCatalogRequest(
        _ request: KeepTalkingActionCatalogRequest,
        context: KeepTalkingContext?
    ) async -> KeepTalkingActionCatalogResult {
        do {
            let remoteNode = try await KeepTalkingNode.findOrCreate(
                request.callerNodeID,
                on: localStore.database
            )

            let deduplicatedQueries = deduplicatedCatalogQueries(
                request.queries
            )
            var items: [KeepTalkingActionCatalogItemResult] = []
            items.reserveCapacity(deduplicatedQueries.count)

            for query in deduplicatedQueries {
                let item = await executeActionCatalogQuery(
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

    func handleIncomingActionCatalogRequest(
        _ request: KeepTalkingActionCatalogRequest
    ) async throws {
        let context = try await requireContext(request.contextID)

        let result = await executeActionCatalogRequest(
            request,
            context: context
        )
        try await sendTrustedEnvelope(
            result,
            cryptorSource: trustedEnvelopeCryptorSource()
        )
    }

    func dispatchActionCatalogRequest(
        targetNodeID: UUID,
        queries: [KeepTalkingActionCatalogQuery],
        context: KeepTalkingContext
    ) async throws -> KeepTalkingActionCatalogResult {
        let deliveryNodeID = try await deliveryNodeID(
            forRemoteOwnerNodeID: targetNodeID
        )
        let request = KeepTalkingActionCatalogRequest(
            contextID: try context.requireID(),
            callerNodeID: config.node,
            targetNodeID: deliveryNodeID,
            queries: queries
        )

        if deliveryNodeID == config.node {
            return await executeActionCatalogRequest(request, context: context)
        }

        try await sendTrustedEnvelope(
            request,
            cryptorSource: trustedEnvelopeCryptorSource()
        )

        return try await waitForActionCatalogResult(
            requestID: request.id,
            timeoutSeconds: Self.actionCatalogResultTimeoutSeconds
        )
    }

    func waitForActionCatalogResult(
        requestID: UUID,
        timeoutSeconds: TimeInterval
    ) async throws -> KeepTalkingActionCatalogResult {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: KeepTalkingActionCatalogResult.self) { group in
                group.addTask { [weak self] in
                    guard let self else {
                        throw KeepTalkingClientError.actionCatalogTimeout(requestID)
                    }
                    return try await withCheckedThrowingContinuation {
                        (
                            continuation: CheckedContinuation<
                                KeepTalkingActionCatalogResult, Error
                            >
                        ) in
                        let isCancelled = self.actionCatalogState.withLockedValue { state in
                            if Task.isCancelled {
                                return true
                            }
                            state.pendingResults[requestID] = continuation
                            return false
                        }
                        if isCancelled {
                            continuation.resume(throwing: CancellationError())
                        }
                    }
                }

                group.addTask { [weak self] in
                    try await Task.sleep(
                        nanoseconds: UInt64(timeoutSeconds * 1_000_000_000)
                    )
                    self?.failPendingActionCatalogRequest(
                        requestID: requestID,
                        error: KeepTalkingClientError.actionCatalogTimeout(requestID)
                    )
                    throw KeepTalkingClientError.actionCatalogTimeout(requestID)
                }

                let first = try await group.next()
                group.cancelAll()
                guard let first else {
                    throw KeepTalkingClientError.actionCatalogTimeout(requestID)
                }
                return first
            }
        } onCancel: { [weak self] in
            // Resolve the pending continuation with CancellationError so the
            // run terminates promptly when the user cancels mid-wait.
            self?.failPendingActionCatalogRequest(
                requestID: requestID,
                error: CancellationError()
            )
        }
    }

    func resolvePendingActionCatalogResult(
        _ result: KeepTalkingActionCatalogResult
    ) -> Bool {
        let continuation = actionCatalogState.withLockedValue { state in
            state.pendingResults.removeValue(forKey: result.requestID)
        }
        guard let continuation else {
            return false
        }
        continuation.resume(returning: result)
        return true
    }

    func failPendingActionCatalogRequest(requestID: UUID, error: Error) {
        let continuation = actionCatalogState.withLockedValue { state in
            state.pendingResults.removeValue(forKey: requestID)
        }
        continuation?.resume(throwing: error)
    }

    func failAllPendingActionCatalogRequests(error: Error) {
        let pending = actionCatalogState.withLockedValue { state in
            let values = Array(state.pendingResults.values)
            state.pendingResults.removeAll()
            return values
        }
        for continuation in pending {
            continuation.resume(throwing: error)
        }
    }

    func enqueueIncomingActionCatalogRequest(
        _ request: KeepTalkingActionCatalogRequest
    ) {
        guard request.targetNodeID == config.node else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.handleIncomingActionCatalogRequest(request)
            } catch {
                self.onLog?(
                    "[action-catalog] incoming request failed id=\(request.id.uuidString.prefix(8)) error=\(error.localizedDescription)"
                )
            }
        }
    }

    private func deduplicatedCatalogQueries(
        _ queries: [KeepTalkingActionCatalogQuery]
    ) -> [KeepTalkingActionCatalogQuery] {
        var seen: Set<String> = []
        var result: [KeepTalkingActionCatalogQuery] = []
        result.reserveCapacity(queries.count)

        for query in queries {
            let argumentsKey: String
            let normalizedArguments =
                KeepTalkingSkillCatalogLoader
                .normalizedFileArguments(query.arguments)
            if query.kind == .skillFile,
                !normalizedArguments.isEmpty,
                let data = try? JSONEncoder().encode(normalizedArguments),
                let json = String(data: data, encoding: .utf8)
            {
                argumentsKey = json
            } else {
                argumentsKey = ""
            }

            let key =
                "\(query.actionID.uuidString.lowercased())::\(query.kind.rawValue)::\(argumentsKey)"
            if seen.contains(key) {
                continue
            }
            seen.insert(key)
            result.append(query)
        }

        return result
    }

    private func executeActionCatalogQuery(
        _ query: KeepTalkingActionCatalogQuery,
        remoteNode: KeepTalkingNode,
        context: KeepTalkingContext?
    ) async -> KeepTalkingActionCatalogItemResult {
        do {
            let action = try await resolveLocalActionForExecution(
                actionID: query.actionID
            )
            guard
                let grant = try await allowedActionScope(
                    node: remoteNode,
                    action: action,
                    context: context
                ),
                !grant.isDenied
            else {
                throw KeepTalkingClientError.actionCallNotAuthorized(
                    action: query.actionID,
                    caller: try remoteNode.requireID(),
                    context: context?.id ?? config.contextID
                )
            }

            switch query.kind {
                case .mcpTools:
                    guard case .mcpBundle = action.payload else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    try await preflightHTTPMCPAuthentication(action: action)
                    let tools = try await mcpManager.listActionTools(
                        action: action
                    )
                    // Filter by the caller's per-grant tool allowlist.
                    // nil allowedTools → all tools visible; non-nil → explicit set.
                    // `.callTool`/`.all` → all tools (nil); a `.verbs` set → its
                    // `.named` tools.
                    let allowedTools = grant.allowedNames(classWildcard: .callTool)
                        .map(Set.init)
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
                        let declaration = await companionLink.catalogue.kind(
                            catalogID: bundle.catalogID,
                            kindName: bundle.kindName
                        )
                    else {
                        throw KeepTalkingClientError.unsupportedActionPayload
                    }
                    // Narrow sub-tools to the caller's grant, exactly as the
                    // mcpTools branch does: inspection answers what the caller
                    // may already call, never more.
                    var projected = declaration
                    if let allowedTools = grant.allowedNames(classWildcard: .callTool)
                        .map(Set.init)
                    {
                        projected.subTools = declaration.subTools?.filter {
                            allowedTools.contains($0.name)
                        }
                    }
                    let isAvailable = await companionLink.catalogue.isConnected(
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
                    // Only a node running a plugin host can own a `.plugin`
                    // action, so this is unreachable for a well-formed query.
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
                    let tools = await filesystemActionManager.availableTools(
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

    private func buildSkillCatalogMetadata(
        _ bundle: KeepTalkingSkillBundle
    ) throws -> KeepTalkingActionCatalogSkillMetadata {
        try skillCatalogLoader.loadMetadata(bundle: bundle)
    }

    private func buildSkillFileCatalogPayload(
        _ bundle: KeepTalkingSkillBundle,
        arguments: [String: Value]?
    ) throws -> KeepTalkingActionCatalogSkillFile {
        try skillCatalogLoader.loadFilePayload(
            bundle: bundle,
            arguments: arguments
        )
    }
}
