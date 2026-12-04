import AIProxy
import FluentKit
import Foundation
import MCP
import NIOConcurrencyHelpers

struct KeepTalkingSkillCatalogContext: Sendable {
    let actionID: UUID
    let ownerNodeID: UUID
    let bundle: KeepTalkingSkillBundle
    let manifestPath: String
    let manifestMetadata: [String: String]
    let referencesFiles: [String]
    let scripts: [String]
    let assets: [String]
    let manifestPreview: String
    let loadError: String?
}

enum KeepTalkingAgentToolRoute: Sendable {
    case actionProxy(KeepTalkingActionToolDefinition)
    case skillMetadata(KeepTalkingSkillCatalogContext)
    case skillFileLocal(KeepTalkingSkillCatalogContext)
    case skillFileRemote(
        actionID: UUID,
        ownerNodeID: UUID,
        skillName: String
    )
}

struct KeepTalkingSemanticRetrievalCatalogEntry: Sendable {
    let actionID: UUID
    let ownerNodeID: UUID
    let bundle: KeepTalkingSemanticRetrievalBundle
}

struct KeepTalkingActionCreationCatalogEntry: Sendable {
    let actionID: UUID
    let ownerNodeID: UUID
    let bundle: KeepTalkingActionCreationBundle
}

/// Mutable class so lazy-registered MCP/skill tools can be appended in-place.
/// The shared cache holds a reference; mutations are visible across runAI calls
/// on the same cached instance without requiring a cache invalidation.
final class KeepTalkingActionRuntimeCatalog: Sendable {
    private struct State: Sendable {
        var catalog: KeepTalkingActionToolCatalog
        var routesByFunctionName: [String: KeepTalkingAgentToolRoute]
    }

    private let state: NIOLockedValueBox<State>
    let actionStubs: [KeepTalkingActionStub]
    let remoteSemanticRetrievalActions: [KeepTalkingSemanticRetrievalCatalogEntry]
    let remoteActionCreationActions: [KeepTalkingActionCreationCatalogEntry]
    let lazyRegistry: KeepTalkingLazyToolRegistry

    var catalog: KeepTalkingActionToolCatalog {
        state.withLockedValue { $0.catalog }
    }

    var routesByFunctionName: [String: KeepTalkingAgentToolRoute] {
        state.withLockedValue { $0.routesByFunctionName }
    }

    init(
        catalog: KeepTalkingActionToolCatalog,
        routesByFunctionName: [String: KeepTalkingAgentToolRoute],
        actionStubs: [KeepTalkingActionStub],
        remoteSemanticRetrievalActions: [KeepTalkingSemanticRetrievalCatalogEntry],
        remoteActionCreationActions: [KeepTalkingActionCreationCatalogEntry],
        lazyRegistry: KeepTalkingLazyToolRegistry
    ) {
        self.state = NIOLockedValueBox(
            State(catalog: catalog, routesByFunctionName: routesByFunctionName)
        )
        self.actionStubs = actionStubs
        self.remoteSemanticRetrievalActions = remoteSemanticRetrievalActions
        self.remoteActionCreationActions = remoteActionCreationActions
        self.lazyRegistry = lazyRegistry
    }

    /// Appends lazily-discovered tool definitions and their routes into the catalog.
    /// Called after MCP/skill schemas are fetched so subsequent runAI calls (with
    /// this cached instance) already include these tools in allTools from the start.
    ///
    /// Dedupes by `functionName` so callers can safely re-publish a definition
    /// without introducing duplicate tool names — important because the skill
    /// action proxy is now registered both eagerly during catalog build and
    /// lazily on first metadata load. The newer definition wins (latest write).
    func append(
        definitions: [KeepTalkingActionToolDefinition],
        routes: [String: KeepTalkingAgentToolRoute]
    ) {
        state.withLockedValue { state in
            var byName: [String: KeepTalkingActionToolDefinition] = [:]
            var order: [String] = []
            for existing in state.catalog.definitions {
                if byName[existing.functionName] == nil {
                    order.append(existing.functionName)
                }
                byName[existing.functionName] = existing
            }
            for incoming in definitions {
                if byName[incoming.functionName] == nil {
                    order.append(incoming.functionName)
                }
                byName[incoming.functionName] = incoming
            }
            state.catalog = KeepTalkingActionToolCatalog(
                definitions: order.compactMap { byName[$0] }
            )
            for (name, route) in routes {
                state.routesByFunctionName[name] = route
            }
        }
    }
}

extension KeepTalkingOrchestrationActuator {
    static var skillCatalogContextLoader: KeepTalkingSkillCatalogLoader {
        KeepTalkingSkillCatalogLoader(
            manifestPreviewMaxCharacters: SkillContentLimits.manifestCharacters,
            filePreviewMaxCharacters: SkillContentLimits.fileCharacters
        )
    }

    @KeepTalkingOperation
    private static func resolveActionRuntimeCatalog(
        _ kt: KeepTalkingClientContext,
        in context: KeepTalkingContext
    ) async throws -> KeepTalkingActionRuntimeCatalog {
        let cacheKey = KeepTalkingAICatalogCacheKey(
            nodeID: kt.config.node,
            contextID: context.id ?? kt.config.contextID
        )
        if let cached = await KeepTalkingActionCatalogCache.shared.catalog(for: cacheKey) {
            return cached
        }

        let fresh = try await buildActionRuntimeCatalog(kt, in: context)
        await KeepTalkingActionCatalogCache.shared.update(fresh, for: cacheKey)

        return fresh
    }

    private static func buildActionRuntimeCatalog(
        _ kt: KeepTalkingClientContext,
        in context: KeepTalkingContext
    ) async throws -> KeepTalkingActionRuntimeCatalog {
        var definitionsByName: [String: KeepTalkingActionToolDefinition] = [:]
        var routesByFunctionName: [String: KeepTalkingAgentToolRoute] = [:]
        var actionStubs: [KeepTalkingActionStub] = []
        var remoteSemanticRetrievalEntries: [KeepTalkingSemanticRetrievalCatalogEntry] = []
        var remoteActionCreationEntries: [KeepTalkingActionCreationCatalogEntry] = []
        let lazyRegistry = KeepTalkingLazyToolRegistry()

        let selfNode = try await KeepTalkingNodesActuator.requireNode(kt.config.node)(kt.context)

        let localActions = try await selfNode.$actions.query(on: kt.localStore.database).all()
        let authorizedLocalActions = try await KeepTalkingActionsActuator.grantedActions(
            localActions,
            for: selfNode,
            context: context
        )(kt.context)

        let storedRemoteActions = try await KeepTalkingAction.query(on: kt.localStore.database)
            .filter(\.$node.$id, .notEqual, kt.config.node)
            .all()
        let grantedRemoteActions = try await KeepTalkingActionsActuator.grantedActions(
            storedRemoteActions,
            for: selfNode,
            context: context
        )(kt.context)
        var remoteActions: [KeepTalkingAction] = []
        remoteActions.reserveCapacity(grantedRemoteActions.count)
        for action in grantedRemoteActions {
            guard
                let ownerNodeID = action.$node.id,
                try await shouldInjectActionIntoCatalog(
                    kt,
                    action,
                    ownerNodeID: ownerNodeID
                )
            else {
                continue
            }
            remoteActions.append(action)
        }

        let allActions = KeepTalkingActionsActuator.deduplicatedAndSortedActions(
            authorizedLocalActions + remoteActions
        )

        for action in allActions {
            guard
                let actionID = action.id,
                let ownerNodeID = action.$node.id
            else {
                continue
            }

            let isCurrentNode = ownerNodeID == kt.config.node
            let supportsWakeAssist = action.blockingAuthorisation == true
            let objectContracts = (action.descriptor?.objects ?? []).map { object in
                KeepTalkingObjectContract(
                    name: object.name ?? "",
                    direction: object.direction,
                    description: object.description,
                    isFile: object.isFile
                )
            }

            switch action.payload {
                case .plugin(let bundle):
                    var resources: [KeepTalkingActionResourceContract] = []
                    var pluginSchema: [String: AIProxyJSONValue]?
                    var unavailableReason: String?
                    #if os(macOS)
                    if isCurrentNode {
                        resources = await declaredResourceContracts(for: bundle)(kt)
                        let liveKind = await kt.companionLink.catalogue.resolvedKind(
                            catalogID: bundle.catalogID,
                            kindName: bundle.kindName
                        )
                        if let liveKind, liveKind.isAvailable {
                            pluginSchema = liveKind.inputSchema
                                .flatMap { KeepTalkingActionToolDefinition.jsonSchema(from: $0) }
                        } else if let liveKind {
                            unavailableReason =
                                "plugin \"\(liveKind.catalogName)\" is not connected to this node"
                        } else {
                            unavailableReason =
                                "plugin kind \"\(bundle.kindName)\" is not registered on this node"
                        }
                    }
                    #endif
                    actionStubs.append(
                        KeepTalkingActionStub(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            name: bundle.name,
                            kind: .plugin,
                            description: action.descriptor?.action?.description
                                ?? bundle.indexDescription,
                            supportsWakeAssist: supportsWakeAssist,
                            isCurrentNode: isCurrentNode,
                            objectContracts: objectContracts,
                            resources: resources,
                            isAvailable: unavailableReason == nil,
                            unavailableReason: unavailableReason
                        )
                    )
                    guard unavailableReason == nil else { continue }
                    let pluginDefinition = makePluginActionProxyDefinition(
                        actionID: actionID,
                        ownerNodeID: ownerNodeID,
                        bundle: bundle,
                        descriptor: action.descriptor,
                        inputSchema: pluginSchema,
                        supportsWakeAssist: supportsWakeAssist
                    )
                    definitionsByName[pluginDefinition.functionName] = pluginDefinition
                    routesByFunctionName[pluginDefinition.functionName] =
                        .actionProxy(pluginDefinition)

                case .mcpBundle(let bundle):
                    let description =
                        action.descriptor?.action?.description
                        ?? bundle.indexDescription
                    actionStubs.append(
                        KeepTalkingActionStub(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            name: bundle.name,
                            kind: .mcp,
                            description: description,
                            supportsWakeAssist: supportsWakeAssist,
                            isCurrentNode: isCurrentNode,
                            objectContracts: objectContracts
                        ))

                case .skill(let bundle):
                    let description =
                        action.descriptor?.action?.description
                        ?? bundle.indexDescription
                    actionStubs.append(
                        KeepTalkingActionStub(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            name: bundle.name,
                            kind: .skill,
                            description: description,
                            supportsWakeAssist: supportsWakeAssist,
                            isCurrentNode: isCurrentNode,
                            objectContracts: objectContracts
                        ))
                    let skillActionDefinition =
                        makeSkillActionProxyDefinition(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            bundle: bundle,
                            descriptor: action.descriptor,
                            supportsWakeAssist: supportsWakeAssist
                        )
                    definitionsByName[skillActionDefinition.functionName] =
                        skillActionDefinition
                    routesByFunctionName[skillActionDefinition.functionName] =
                        .actionProxy(skillActionDefinition)

                case .primitive(let bundle):
                    let description =
                        action.descriptor?.action?.description
                        ?? bundle.indexDescription
                    actionStubs.append(
                        KeepTalkingActionStub(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            name: bundle.name,
                            kind: .primitive,
                            description: description,
                            supportsWakeAssist: supportsWakeAssist,
                            isCurrentNode: isCurrentNode,
                            objectContracts: objectContracts
                        ))
                    let primitiveActionDefinition =
                        makePrimitiveActionProxyDefinition(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            bundle: bundle,
                            descriptor: action.descriptor,
                            supportsWakeAssist: supportsWakeAssist
                        )(kt)
                    definitionsByName[primitiveActionDefinition.functionName] =
                        primitiveActionDefinition
                    routesByFunctionName[primitiveActionDefinition.functionName] =
                        .actionProxy(primitiveActionDefinition)

                case .semanticRetrieval(let bundle):
                    // Skip the local node's own semantic retrieval; it is served
                    // transparently by the built-in kt_search_threads tool.
                    guard !isCurrentNode else { continue }
                    remoteSemanticRetrievalEntries.append(
                        KeepTalkingSemanticRetrievalCatalogEntry(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            bundle: bundle
                        )
                    )

                case .actionCreation(let bundle):
                    // Skip the local node's own action-creation capability; it
                    // is served transparently by the built-in kt_create_action
                    // tool (which also fans a targeted request out to peers).
                    guard !isCurrentNode else { continue }
                    remoteActionCreationEntries.append(
                        KeepTalkingActionCreationCatalogEntry(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            bundle: bundle
                        )
                    )

                case .filesystem(let bundle):
                    let description =
                        action.descriptor?.action?.description
                        ?? bundle.indexDescription
                    actionStubs.append(
                        KeepTalkingActionStub(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            name: bundle.name,
                            kind: .filesystem,
                            description: description,
                            supportsWakeAssist: supportsWakeAssist,
                            isCurrentNode: isCurrentNode,
                            objectContracts: objectContracts
                        ))

                case .acp(let bundle):
                    let description =
                        action.descriptor?.action?.description
                        ?? bundle.indexDescription
                    actionStubs.append(
                        KeepTalkingActionStub(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            name: bundle.name,
                            kind: .acp,
                            description: description,
                            supportsWakeAssist: supportsWakeAssist,
                            isCurrentNode: isCurrentNode,
                            objectContracts: objectContracts
                        ))
                    let acpActionDefinition =
                        makeACPActionProxyDefinition(
                            actionID: actionID,
                            ownerNodeID: ownerNodeID,
                            bundle: bundle,
                            descriptor: action.descriptor,
                            supportsWakeAssist: supportsWakeAssist
                        )
                    definitionsByName[acpActionDefinition.functionName] =
                        acpActionDefinition
                    routesByFunctionName[acpActionDefinition.functionName] =
                        .actionProxy(acpActionDefinition)
            }
        }

        return KeepTalkingActionRuntimeCatalog(
            catalog: KeepTalkingActionToolCatalog(
                definitions: Array(definitionsByName.values).sorted {
                    $0.functionName < $1.functionName
                }
            ),
            routesByFunctionName: routesByFunctionName,
            actionStubs: actionStubs.sorted {
                $0.actionID.uuidString < $1.actionID.uuidString
            },
            remoteSemanticRetrievalActions: remoteSemanticRetrievalEntries.sorted {
                $0.actionID.uuidString < $1.actionID.uuidString
            },
            remoteActionCreationActions: remoteActionCreationEntries.sorted {
                $0.actionID.uuidString < $1.actionID.uuidString
            },
            lazyRegistry: lazyRegistry
        )
    }

    private static func shouldInjectActionIntoCatalog(
        _ kt: KeepTalkingClientContext,
        _ action: KeepTalkingAction,
        ownerNodeID: UUID
    ) async throws -> Bool {
        if ownerNodeID == kt.config.node {
            return true
        }
        let deliveryNodeID = try await KeepTalkingActionsActuator.deliveryNodeID(
            forRemoteOwnerNodeID: ownerNodeID
        )(kt.context)
        if deliveryNodeID == kt.config.node || kt.client.isNodeOnline(deliveryNodeID) {
            return true
        }
        return action.blockingAuthorisation == true
    }

    static func loadSkillCatalogContext(
        actionID: UUID,
        ownerNodeID: UUID,
        bundle: KeepTalkingSkillBundle
    ) -> KeepTalkingSkillCatalogContext {
        do {
            return try skillCatalogContextLoader.loadContext(
                actionID: actionID,
                ownerNodeID: ownerNodeID,
                bundle: bundle
            )
        } catch {
            return KeepTalkingSkillCatalogContext(
                actionID: actionID,
                ownerNodeID: ownerNodeID,
                bundle: bundle,
                manifestPath: bundle.directory.map {
                    SkillDirectoryDefinitions.entryURL(.manifest, in: $0).path
                } ?? "",
                manifestMetadata: [:],
                referencesFiles: [],
                scripts: [],
                assets: [],
                manifestPreview: "",
                loadError: error.localizedDescription
            )
        }
    }

    static func resolveSkillFileURL(
        _ rawPath: String,
        skillDirectory: URL?
    ) throws -> URL {
        try skillCatalogContextLoader.resolveSkillFileURL(
            rawPath,
            skillDirectory: skillDirectory
        )
    }
}

#if os(macOS)
extension KeepTalkingOrchestrationActuator {
    /// The resources a local plugin action's kind declares.
    @KeepTalkingOperation
    private static func declaredResourceContracts(
        _ kt: KeepTalkingClientContext,
        for bundle: KeepTalkingPluginBundle
    ) async -> [KeepTalkingActionResourceContract] {
        let kind = await kt.companionLink.catalogue.kind(
            catalogID: bundle.catalogID,
            kindName: bundle.kindName
        )

        return (kind?.resources ?? []).compactMap { $0.sanitized() }.map { resource in
            KeepTalkingActionResourceContract(
                uri: resource.uri,
                name: resource.displayName,
                description: resource.description,
                mimeType: resource.mimeType,
                size: resource.size
            )
        }
    }
}
#endif
