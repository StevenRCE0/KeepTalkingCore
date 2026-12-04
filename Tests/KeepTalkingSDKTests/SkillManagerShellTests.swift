import Foundation
import MCP
import Testing

@testable import KeepTalkingSDK

/// Exercises the agent-facing `kt_shell` tool interface end-to-end (real
/// subprocess exec, NO LLM/agent loop): the tool surface `makeSkillTools`
/// advertises, the `executeShellCommand` handler, the `executeSkillToolCalls`
/// dispatch the agent's tool calls flow through, manifest env injection +
/// expansion, path scrubbing, workspace cwd, and exec under the seatbelt sandbox.
struct SkillManagerShellTests {

    // MARK: - Helpers

    private func makeManager(timeout: TimeInterval = 15) -> SkillManager {
        SkillManager(
            nodeConfig: KeepTalkingConfig(contextID: UUID(), node: UUID()),
            scriptTimeoutSeconds: timeout
        )
    }

    private func makeFixtureDirectory() throws -> URL {
        // Resolve symlinks so the path the sandbox profile grants (standardized)
        // matches the canonical path seatbelt evaluates against (/var → /private/var).
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return directory.resolvingSymlinksInPath()
    }

    private func toolText(_ message: AIMessage?) -> String? {
        if case .text(let value)? = message?.content { return value }
        return nil
    }

    /// Execution needs a platform script executor; without one the shell
    /// tool is neither offered nor runnable.
    static let canExecute = DefaultSkillScriptExecutor.current != nil

    // MARK: - Tool surface

    @Test(
        "kt_shell is advertised to the agent when execution is available",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellToolIsExposed() async throws {
        let manager = makeManager()
        let context = SkillManifestContext(
            manifestText: "", manifestMetadata: [:], referencesFiles: [],
            scripts: [], assets: [])
        let tools = await manager.makeSkillTools(context: context)
        #expect(tools.contains { $0.functionName == SkillManager.shellToolName })
    }

    // MARK: - Execution

    @Test(
        "kt_shell runs a command and reports stdout + exit code",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellRunsCommand() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let block = try await manager.executeShellCommand(
            ["command": .string("echo hello-shell")],
            actionID: UUID(), skillDirectory: nil, workspaceDirectory: workspace)

        #expect(block.contains("exit_code: 0"))
        #expect(block.contains("hello-shell"))
    }

    @Test(
        "kt_shell is a real shell: pipes and redirection work",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellSupportsPipesAndRedirection() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let piped = try await manager.executeShellCommand(
            ["command": .string("echo hi | tr 'a-z' 'A-Z'")],
            actionID: UUID(), skillDirectory: nil, workspaceDirectory: workspace)
        #expect(piped.contains("HI"))

        let redirected = try await manager.executeShellCommand(
            ["command": .string("printf 'piped' > out.txt && cat out.txt")],
            actionID: UUID(), skillDirectory: nil, workspaceDirectory: workspace)
        #expect(redirected.contains("piped"))
        #expect(redirected.contains("exit_code: 0"))
    }

    @Test(
        "kt_shell uses the thread workspace as its working directory",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellUsesWorkspaceAsCwd() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let block = try await manager.executeShellCommand(
            ["command": .string("printf 'CWD-OK' > probe.txt")],
            actionID: UUID(), skillDirectory: nil, workspaceDirectory: workspace)
        #expect(block.contains("exit_code: 0"))

        let probe = workspace.appendingPathComponent("probe.txt")
        #expect(FileManager.default.fileExists(atPath: probe.path))
        #expect((try? String(contentsOf: probe, encoding: .utf8)) == "CWD-OK")
    }

    @Test(
        "kt_shell exposes the workspace as $KT_WORKSPACE",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellInjectsWorkspaceEnvironmentVariable() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        // The scrubber renders workspace paths as `$KT_WORKSPACE` in output the
        // model reads back, so the variable must actually resolve when a later
        // command reuses it — unset, it would expand to "" and retarget the path.
        let block = try await manager.executeShellCommand(
            ["command": .string("printf 'WS-ENV-OK' > \"$KT_WORKSPACE/env-probe.txt\"")],
            actionID: UUID(), skillDirectory: nil, workspaceDirectory: workspace)
        #expect(block.contains("exit_code: 0"))

        let probe = workspace.appendingPathComponent("env-probe.txt")
        #expect((try? String(contentsOf: probe, encoding: .utf8)) == "WS-ENV-OK")
    }

    @Test(
        "kt_shell expands a manifest resource handle to the real path",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellExpandsManifestHandle() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let resource = workspace.appendingPathComponent("note.txt")
        try "MANIFEST-RESOURCE-BODY".write(to: resource, atomically: true, encoding: .utf8)
        let manifest = KTResourceManifest.build(
            grantedCandidates: [
                .init(
                    kind: .attachment, id: UUID(), path: resource,
                    direction: .read, displayName: "note.txt", isDirectory: false)
            ],
            umbrellaAttachmentsDir: nil)
        let key = try #require(manifest.entries.first?.envKey)

        // The shell — not KeepTalking — expands $KEY to the injected path, so the
        // file content is what reaches stdout.
        let block = try await manager.executeShellCommand(
            ["command": .string("cat \"$\(key)\"")],
            actionID: UUID(), skillDirectory: nil,
            manifest: manifest, workspaceDirectory: workspace)
        #expect(block.contains("MANIFEST-RESOURCE-BODY"))
        #expect(block.contains("exit_code: 0"))
    }

    @Test(
        "kt_shell scrubs the absolute resource path back to its handle",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellSanitizesAbsolutePaths() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let resource = workspace.appendingPathComponent("secret-location.txt")
        try "x".write(to: resource, atomically: true, encoding: .utf8)
        let manifest = KTResourceManifest.build(
            grantedCandidates: [
                .init(
                    kind: .otb, id: UUID(), path: resource,
                    direction: .read, displayName: "secret-location.txt",
                    isDirectory: false)
            ],
            umbrellaAttachmentsDir: nil)
        let key = try #require(manifest.entries.first?.envKey)
        let canonicalPath = try #require(manifest.entries.first?.path?.path)

        // echo prints the real (canonical) path; the result block must show the
        // $KEY handle instead, never the staging location.
        let block = try await manager.executeShellCommand(
            ["command": .string("printf '%s' \"$\(key)\"")],
            actionID: UUID(), skillDirectory: nil,
            manifest: manifest, workspaceDirectory: workspace)
        #expect(block.contains("$\(key)"))
        // The stdout section must not leak the raw absolute path.
        let stdoutSection = block.components(separatedBy: "stdout:").last ?? ""
        #expect(!stdoutSection.contains(canonicalPath))
    }

    @Test("kt_shell rejects an empty command")
    func shellRejectsEmptyCommand() async throws {
        let manager = makeManager()
        await #expect(throws: SkillManagerError.self) {
            _ = try await manager.executeShellCommand(
                ["command": .string("   ")],
                actionID: UUID(), skillDirectory: nil)
        }
    }

    // MARK: - Tool-call dispatch (the path the agent's tool calls flow through)

    @Test(
        "a kt_shell tool call routes through executeSkillToolCalls",
        .enabled(if: Self.canExecute, "no script executor on this platform"))
    func shellRoutesThroughToolCallDispatch() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let context = SkillManifestContext(
            manifestText: "", manifestMetadata: [:],
            referencesFiles: [], scripts: [], assets: [])
        let toolCall = AIToolCall(
            id: "call-1", name: SkillManager.shellToolName,
            argumentsJSON: "{\"command\":\"echo routed-ok\"}")

        let messages = try await manager.executeSkillToolCalls(
            [toolCall], actionID: UUID(), skillDirectory: nil,
            manifestContext: context, sandboxPolicy: nil, scriptTrace: nil,
            attachmentsDir: nil, manifest: nil, workspaceDirectory: workspace)

        #expect(messages.count == 1)
        #expect(messages.first?.role == .tool)
        let payload = try #require(toolText(messages.first))
        #expect(payload.contains("routed-ok"))
        #expect(payload.contains("exit_code: 0"))
    }

    // MARK: - Sandboxed exec

    #if os(macOS)
    @Test("kt_shell can exec system tools under the seatbelt sandbox")
    func shellExecsSystemToolsUnderSandbox() async throws {
        let workspace = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let manager = makeManager()

        let granted = workspace.appendingPathComponent("sbx.txt")
        try "SANDBOXED-OK".write(to: granted, atomically: true, encoding: .utf8)

        // execute + read verbs, workspace granted read/write. Compiling the policy
        // proves the broadened interpreter/system-bin exec grants let /bin/cat run.
        let descriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(
                description: "", verbs: [.execute, .read, .ls]),
            directories: ["work": workspace],
            directoryDirections: ["work": .inputOutput])
        let policy = try SeatbeltSandbox().compilePolicy(descriptor: descriptor)

        // `$WORK` is injected by the sandbox from the directory label.
        let block = try await manager.executeShellCommand(
            ["command": .string("cat \"$WORK/sbx.txt\"")],
            actionID: UUID(), skillDirectory: nil,
            sandboxPolicy: policy, workspaceDirectory: workspace)
        #expect(block.contains("SANDBOXED-OK"))
        #expect(block.contains("exit_code: 0"))
    }

    @Test("callAction breaks after one turn when turn.toolsExecutedNatively is true")
    func skillManagerSkipsDuplicateToolExecution() async throws {
        let skillDir = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: skillDir) }
        try "---\nname: test-skill\ndescription: native-tools\n---\nBody\n".write(
            to: skillDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )

        let action = KeepTalkingAction(
            id: UUID(),
            payload: .skill(
                KeepTalkingSkillBundle(
                    name: "test-skill",
                    indexDescription: "Test skill",
                    directory: skillDir
                )
            ),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
        let manager = makeManager()
        let connector = NativeLoopStubConnector()
        let call = KeepTalkingActionCall(action: try #require(action.id), arguments: [:])

        let result = try await manager.callAction(
            action: action,
            call: call,
            connector: connector,
            model: "stub-model"
        )
        #expect(await connector.turnCount == 1)
        #expect(result.isError == false)
        if case .text(let text, _, _) = result.content.first {
            #expect(text == "native-done")
        } else {
            Issue.record("Expected assistant text content")
        }
    }
    #endif
}

private actor NativeLoopStubConnector: AIConnector {
    nonisolated let capabilities = AIConnectorCapabilities(
        supportsNativeToolCalling: true,
        supportsThinking: false,
        executesToolsNatively: true
    )

    private(set) var turnCount = 0

    func completeTurn(
        messages: [AIMessage],
        tools: [KeepTalkingActionToolDefinition],
        model: String,
        toolChoice: AIToolChoice?,
        stage: AIStage,
        configuration: AITurnConfiguration?,
        toolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
    ) async throws -> AITurnResult {
        turnCount += 1
        return AITurnResult(
            assistantText: "native-done",
            thinking: nil,
            toolCalls: [
                AIToolCall(
                    id: "native-call-1",
                    name: "nonexistent_already_executed_tool",
                    argumentsJSON: "{}"
                )
            ],
            toolsExecutedNatively: true
        )
    }
}
