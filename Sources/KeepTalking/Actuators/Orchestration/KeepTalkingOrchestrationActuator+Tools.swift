import Foundation

/// Built-in tool registration for AI orchestration turns.
extension KeepTalkingOrchestrationActuator {
    /// Explicit feature toggles controlling which built-in and conditional tools
    /// are exposed for a single AI orchestration turn.
    struct BuiltInToolPolicy: Sendable {
        let supportsToolCalling: Bool
        let webSearchEnabled: Bool
        let webFetchEnabled: Bool
        let pluginResourcesEnabled: Bool

        init(
            _ kt: KeepTalkingClientContext,
            runtimeCatalog: KeepTalkingActionRuntimeCatalog,
            supportsToolCalling: Bool
        ) {
            self.supportsToolCalling = supportsToolCalling
            self.webSearchEnabled = kt.webSearchProvider != nil
            self.webFetchEnabled = kt.webFetchProvider != nil
            self.pluginResourcesEnabled = runtimeCatalog.actionStubs.contains {
                !$0.resources.isEmpty
            }
        }

        init(
            supportsToolCalling: Bool = true,
            webSearchEnabled: Bool = true,
            webFetchEnabled: Bool = true,
            pluginResourcesEnabled: Bool = false
        ) {
            self.supportsToolCalling = supportsToolCalling
            self.webSearchEnabled = webSearchEnabled
            self.webFetchEnabled = webFetchEnabled
            self.pluginResourcesEnabled = pluginResourcesEnabled
        }
    }

    /// Returns all tool definitions registered for a main AI orchestration turn,
    /// respecting model capabilities and client-level tool toggles.
    @KeepTalkingOperation
    private static func registeredTools(
        _ kt: KeepTalkingClientContext,
        runtimeCatalog: KeepTalkingActionRuntimeCatalog,
        supportsToolCalling: Bool
    ) -> [KeepTalkingActionToolDefinition] {
        let policy = BuiltInToolPolicy(
            kt,
            runtimeCatalog: runtimeCatalog,
            supportsToolCalling: supportsToolCalling
        )
        return registeredTools(
            policy: policy,
            workspaceTools: { KeepTalkingWorkspaceActuator.workspaceTools()(kt) }
        )
    }

    static func registeredTools(
        policy: BuiltInToolPolicy,
        workspaceTools: () -> [KeepTalkingActionToolDefinition] = { [] }
    ) -> [KeepTalkingActionToolDefinition] {
        guard policy.supportsToolCalling else {
            return []
        }

        var tools = coreBuiltInTools()
        if policy.webSearchEnabled {
            tools.append(makeWebSearchTool())
        }
        if policy.webFetchEnabled {
            tools.append(makeWebFetchTool())
        }
        if policy.pluginResourcesEnabled {
            tools.append(makePluginResourcesTool())
        }
        tools.append(contentsOf: workspaceTools())
        return tools
    }

    private static func coreBuiltInTools() -> [KeepTalkingActionToolDefinition] {
        [
            // Action & skill meta-tools
            makeRunActionTool(),
            makeKtSkillMetainfoTool(),
            makeCreateActionTool(),
            makeEvaluateJSTool(),

            // Context, resource & thread tools
            makeContextAttachmentListingTool(),
            makeResourceReadTool(),
            makeContextAttachmentUpdateMetadataTool(),
            makeSearchThreadsTool(),
            makeSendFileTool(),

            // Conversation & side-note tools
            makeMarkTurningPointTool(),
            makeMarkChitterChatterTool(),
            makeUpdateSideNoteTool(),
            makeArchiveSideNoteTool(),
        ]
    }
}
