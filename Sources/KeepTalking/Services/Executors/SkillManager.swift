//
//  SkillManager.swift
//  KeepTalking
//
//  Created by 砚渤 on 28/02/2026.
//

import AIProxy
import Foundation
import MCP

public enum SkillManagerError: LocalizedError {
    case invalidAction
    case missingActionID
    case missingAIConnector
    case invalidSkillDirectory(URL)
    case missingSkillManifest(URL)
    case invalidToolArguments(String)
    case invalidSkillPath(String)
    case scriptExecutionUnavailableOnThisPlatform
    case toolCallTimedOut(UUID, TimeInterval)

    public var errorDescription: String? {
        switch self {
            case .invalidAction:
                return "Action payload is not a skill bundle."
            case .missingActionID:
                return "Action must have an ID before registration."
            case .missingAIConnector:
                return
                    "OpenAI is not configured for skill execution. Set OPENAI_API_KEY."
            case .invalidSkillDirectory(let url):
                return "Skill directory does not exist or is not readable: \(url.path)"
            case .missingSkillManifest(let url):
                return "Skill manifest not found: \(url.path)"
            case .invalidToolArguments(let raw):
                return "Tool arguments are not valid JSON object: \(raw)"
            case .invalidSkillPath(let path):
                return "Requested path is outside the skill directory: \(path)"
            case .scriptExecutionUnavailableOnThisPlatform:
                return "Skill script execution is unavailable on this platform."
            case .toolCallTimedOut(let actionID, let timeout):
                return
                    "Timed out waiting for skill script action=\(actionID) after \(Int(timeout))s."
        }
    }
}

struct SkillManifestContext: Sendable {
    let manifestText: String
    let manifestMetadata: [String: String]
    let referencesFiles: [String]
    let scripts: [String]
    let assets: [String]
}

/// Executes skill-backed actions by exposing skill files and scripts as AI tools.
public actor SkillManager {
    static let getFileToolName = "kt_skill_get_file"
    static let listFilesToolName = "kt_skill_list_files"
    static let shellToolName = "kt_shell"

    /// Set only for the standalone planner manager (`init(aiConnector:)`);
    /// node runtimes pass a connector per `callAction`.
    public nonisolated let aiConnector: (any AIConnector)?
    let scriptExecutor: (any SkillScriptExecuting)?
    let scriptTimeoutSeconds: TimeInterval

    private(set) public var onLog: ((String) -> Void)?
    var skillBundlesByActionID: [UUID: KeepTalkingSkillBundle] = [:]

    /// Creates a skill manager for a node runtime. It holds no connector:
    /// each `callAction` brings the one its caller resolved for that run.
    public init(
        nodeConfig _: KeepTalkingConfig,
        scriptExecutor: (any SkillScriptExecuting)? =
            DefaultSkillScriptExecutor.current,
        scriptTimeoutSeconds: TimeInterval = 20
    ) {
        self.aiConnector = nil
        self.scriptExecutor = scriptExecutor
        self.scriptTimeoutSeconds = scriptTimeoutSeconds
    }

    /// Creates a standalone skill manager with only an AI connector.
    /// Intended for planning and analysis tasks that do not require script execution.
    public init(aiConnector: any AIConnector) {
        self.aiConnector = aiConnector
        self.scriptExecutor = nil
        self.scriptTimeoutSeconds = 20
        self.onLog = nil
    }

    public func setLogHandler(_ handler: ((String) -> Void)?) {
        self.onLog = handler
    }

    /// Registers a skill action so it can be resolved and executed later.
    public func registerSkillAction(_ action: KeepTalkingAction) async throws {
        guard case .skill(let skillBundle) = action.payload else {
            throw SkillManagerError.invalidAction
        }
        guard let actionID = action.id else {
            throw SkillManagerError.missingActionID
        }
        if let directory = skillBundle.directory {
            try validateSkillDirectory(directory)
        }
        skillBundlesByActionID[actionID] = skillBundle
    }

    /// Re-registers a skill action after its bundle metadata changes.
    public func refreshSkillAction(_ action: KeepTalkingAction) async throws {
        guard let actionID = action.id else {
            throw SkillManagerError.missingActionID
        }
        skillBundlesByActionID.removeValue(forKey: actionID)
        try await registerSkillAction(action)
    }

    /// Removes the runtime state associated with a skill action.
    public func unregisterAction(actionID: UUID) async {
        skillBundlesByActionID.removeValue(forKey: actionID)
    }

    /// Ensures a skill action is registered before use.
    public func registerIfNeeded(_ action: KeepTalkingAction) async throws {
        guard let actionID = action.id else {
            throw SkillManagerError.missingActionID
        }
        if skillBundlesByActionID[actionID] == nil {
            try await registerSkillAction(action)
        }
    }

    #if os(macOS)
    /// Executes a skill action by planning tool usage with the configured AI connector.
    ///
    /// `connector` and `model` are the ACT role the caller resolved for this
    /// run (the client asks its agent configuration provider per call).
    public func callAction(
        action: KeepTalkingAction,
        call: KeepTalkingActionCall,
        sandboxPolicy: KTSandboxPolicy? = nil,
        connector aiConnector: any AIConnector,
        model: String,
        attachmentsDir: URL? = nil,
        manifest: KTResourceManifest? = nil,
        workspaceDirectory: URL? = nil
    ) async throws -> (content: [MCP.Tool.Content], isError: Bool?) {
        guard let actionID = action.id else {
            throw SkillManagerError.missingActionID
        }
        guard case .skill(let skillBundle) = action.payload else {
            throw SkillManagerError.invalidAction
        }

        try await registerIfNeeded(action)

        let resolvedContext = try loadManifestContext(
            for: skillBundle.directory,
            parameters: skillBundle.parameters
        )
        let tools = makeSkillTools(context: resolvedContext)
        var messages: [AIMessage] = [
            .system(
                makeSkillSystemPrompt(
                    actionID: actionID,
                    bundle: skillBundle,
                    call: call,
                    manifestContext: resolvedContext
                )
            ),
            .user(makeSkillUserPrompt(call: call)),
        ]
        if let block = manifest?.promptBlock() {
            messages.append(.user(block))
        }

        var latestAssistantText: String?
        let scriptTrace = SkillScriptTraceCollector()
        let nativeToolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
        if aiConnector.capabilities.executesToolsNatively {
            nativeToolExecutor = { [weak manager = self] toolCalls in
                try Task.checkCancellation()
                guard let manager else { return [] }
                return try await manager.executeSkillToolCalls(
                    toolCalls,
                    actionID: actionID,
                    skillDirectory: skillBundle.directory,
                    manifestContext: resolvedContext,
                    sandboxPolicy: sandboxPolicy,
                    scriptTrace: scriptTrace,
                    attachmentsDir: attachmentsDir,
                    manifest: manifest,
                    workspaceDirectory: workspaceDirectory
                )
            }
        } else {
            nativeToolExecutor = nil
        }

        for _ in 0..<8 {
            try Task.checkCancellation()
            let turn = try await aiConnector.completeTurn(
                messages: messages,
                tools: tools,
                model: model,
                toolChoice: nil,
                stage: .execution,
                toolExecutor: nativeToolExecutor
            )

            if let assistantMessage = assistantMessage(from: turn) {
                messages.append(assistantMessage)
            }
            if let assistantText = turn.assistantText,
                !assistantText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty
            {
                latestAssistantText = assistantText
            }

            if turn.toolsExecutedNatively { break }
            guard !turn.toolCalls.isEmpty else { break }

            messages.append(
                contentsOf: try await executeSkillToolCalls(
                    turn.toolCalls,
                    actionID: actionID,
                    skillDirectory: skillBundle.directory,
                    manifestContext: resolvedContext,
                    sandboxPolicy: sandboxPolicy,
                    scriptTrace: scriptTrace,
                    attachmentsDir: attachmentsDir,
                    manifest: manifest,
                    workspaceDirectory: workspaceDirectory
                )
            )
        }

        // If a script actually ran, return its structured result block as
        // the final tool content. The outer chat's Output parser splits
        // `command:\n…\nexit_code: N\nstdout:\n…\nstderr:\n…` into the
        // collapsible parameter rows so the user sees real terminal
        // output instead of just the inner agent's prose summary.
        let summary = latestAssistantText ?? "Skill execution completed."
        let finalText: String
        if let block = scriptTrace.lastResultBlock() {
            finalText = "\(block)\n\nsummary: \(summary)"
        } else {
            finalText = summary
        }
        return (
            content: [.text(text: finalText, annotations: nil, _meta: nil)],
            isError: false
        )
    }

    #endif

    /// Returns the external tool names exposed by a skill action.
    public func listActionToolNames(action: KeepTalkingAction) async throws
        -> [String]
    {
        guard case .skill(let bundle) = action.payload else {
            throw SkillManagerError.invalidAction
        }
        let trimmed = bundle.name.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if trimmed.isEmpty {
            return ["skill_action"]
        }
        return [trimmed]
    }
}
