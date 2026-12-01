import Foundation
import Testing

@testable import KeepTalkingSDK

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct Batch1CleanlinessAndStateTests {
    @Test("BoundedMap evicts oldest entries in FIFO order and refreshes updated keys")
    func boundedMapEviction() {
        var map = BoundedMap<String, Int>(capacity: 2)
        map.set(1, forKey: "a")
        map.set(2, forKey: "b")
        // Refresh "a" so "b" becomes oldest.
        map.set(10, forKey: "a")
        map.set(3, forKey: "c")

        #expect(map.count == 2)
        #expect(map["b"] == nil)
        #expect(map["a"] == 10)
        #expect(map["c"] == 3)

        #expect(map.removeValue(forKey: "a") == 10)
        #expect(map.count == 1)
        map.removeAll()
        #expect(map.isEmpty)
    }

    @Test("PathContainment handles root '/', rejects sibling prefixes, and resolves symlinks")
    func pathContainmentChecks() throws {
        #expect(PathContainment.isWithin(path: "/etc/hosts", root: "/"))
        #expect(PathContainment.isWithin(path: "/tmp/work", root: "/tmp/work"))
        #expect(PathContainment.isWithin(path: "/tmp/work/file.txt", root: "/tmp/work"))
        #expect(!PathContainment.isWithin(path: "/tmp/work-secrets/file.txt", root: "/tmp/work"))

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-path-containment-\(UUID().uuidString)", isDirectory: true)
        let allowedDir = tempRoot.appendingPathComponent("allowed", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: allowedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let insideFile = allowedDir.appendingPathComponent("ok.txt")
        let outsideFile = outsideDir.appendingPathComponent("secret.txt")
        let escapeLink = allowedDir.appendingPathComponent("escape")
        try Data("ok".utf8).write(to: insideFile)
        try Data("secret".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)

        #expect(PathContainment.resolvedURL(insideFile, containedIn: [allowedDir]) != nil)
        #expect(PathContainment.resolvedURL(escapeLink, containedIn: [allowedDir]) == nil)
    }

    @Test("ScriptResultBlockParser preserves field order and rejects non-command blocks")
    func scriptResultBlockParser() {
        let nonScript = "stdout: hello\nexit_code: 0"
        #expect(ScriptResultBlockParser.parseFields(nonScript).isEmpty)
        #expect(ScriptResultBlockParser.parseParameters(nonScript).isEmpty)

        let block = """
            command: echo hi
            exit_code: 0
            stdout: hi
            stderr:
            summary: Printed hi
            """
        let fields = ScriptResultBlockParser.parseFields(block)
        #expect(fields.map(\.key) == ["command", "exit_code", "stdout", "stderr", "summary"])
        #expect(fields[0].value == "echo hi")
        #expect(fields[3].value == "<empty>")

        let params = ScriptResultBlockParser.parseParameters(block)
        #expect(params["exit_code"] == "0")
        #expect(params["summary"] == "Printed hi")
    }

    @Test("OpenAIConnector and AnthropicConnector honor explicit .custom(baseURL:) over env vars")
    func connectorsPreferExplicitCustomBaseURL() async throws {
        let prevOpenAIBase = ProcessInfo.processInfo.environment["OPENAI_BASE_URL"]
        let prevAnthropicBase = ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"]
        setenv("OPENAI_BASE_URL", "https://env-override.example.com", 1)
        setenv("ANTHROPIC_BASE_URL", "https://env-override.example.com", 1)
        defer {
            if let prevOpenAIBase {
                setenv("OPENAI_BASE_URL", prevOpenAIBase, 1)
            } else {
                unsetenv("OPENAI_BASE_URL")
            }
            if let prevAnthropicBase {
                setenv("ANTHROPIC_BASE_URL", prevAnthropicBase, 1)
            } else {
                unsetenv("ANTHROPIC_BASE_URL")
            }
        }

        let openAI = try OpenAIConnector(
            apiKey: "test-key",
            endpoint: nil,
            backend: .custom(baseURL: "https://custom-openai.example.com/v1")
        )
        let openAIModelsURL = await openAI.modelsURL
        #expect(openAIModelsURL.absoluteString == "https://custom-openai.example.com/v1/models")

        let anthropic = try AnthropicConnector(
            apiKey: "test-key",
            endpoint: nil,
            backend: .custom(baseURL: "https://custom-anthropic.example.com")
        )
        let anthropicModelsURL = await anthropic.modelsURL
        #expect(anthropicModelsURL.absoluteString == "https://custom-anthropic.example.com/v1/models")
    }

    @Test("ChatCompletionsWebToolSupport.isAllowedHost blocks lookalike domains")
    func webToolHostValidation() {
        #expect(
            ChatCompletionsWebToolSupport.isAllowedHost(
                URL(string: "https://openrouter.ai/api")!,
                domain: "openrouter.ai"
            )
        )
        #expect(
            ChatCompletionsWebToolSupport.isAllowedHost(
                URL(string: "https://api.openrouter.ai/api/v1")!,
                domain: "openrouter.ai"
            )
        )
        #expect(
            !ChatCompletionsWebToolSupport.isAllowedHost(
                URL(string: "https://openrouter.ai.attacker.com/api")!,
                domain: "openrouter.ai"
            )
        )
        #expect(
            !ChatCompletionsWebToolSupport.isAllowedHost(
                URL(string: "https://evil-openrouter.ai/api")!,
                domain: "openrouter.ai"
            )
        )
    }

    @Test("KeepTalkingActionRuntimeCatalog handles concurrent append and reads safely")
    func runtimeCatalogConcurrentAppendAndRead() async {
        let catalog = KeepTalkingActionRuntimeCatalog(
            catalog: KeepTalkingActionToolCatalog(definitions: []),
            routesByFunctionName: [:],
            actionStubs: [],
            remoteSemanticRetrievalActions: [],
            remoteActionCreationActions: [],
            lazyRegistry: KeepTalkingLazyToolRegistry()
        )
        let owner = UUID()

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let actionID = UUID()
                    let name = "tool_\(i)"
                    let def = KeepTalkingActionToolDefinition(
                        functionName: name,
                        actionID: actionID,
                        ownerNodeID: owner,
                        source: .mcp,
                        description: "Tool \(i)",
                        parameters: [:]
                    )
                    catalog.append(
                        definitions: [def],
                        routes: [name: .actionProxy(def)]
                    )
                    _ = catalog.catalog.definitions.count
                    _ = catalog.routesByFunctionName[name]
                }
            }
        }

        #expect(catalog.catalog.definitions.count == 24)
        #expect(catalog.routesByFunctionName.count == 24)
    }

    @Test("FrameTransportCrypto supports empty voice plaintext and throws on invalid nonce")
    func voiceFrameCryptoEdgeCases() throws {
        let secret = Data(repeating: 7, count: 32)
        let sessionID = UUID()

        #expect(throws: KeepTalkingFrameTransportCryptoError.self) {
            try KeepTalkingFrameTransportCrypto.sealVoiceFrame(
                secret: secret,
                sessionID: sessionID,
                nonce12: Data([1, 2, 3]),
                plaintext: Data("hi".utf8)
            )
        }

        let nonce = Data(repeating: 1, count: KeepTalkingFrameTransportCrypto.voiceNonceSize)
        let sealedEmpty = try KeepTalkingFrameTransportCrypto.sealVoiceFrame(
            secret: secret,
            sessionID: sessionID,
            nonce12: nonce,
            plaintext: Data()
        )
        let opened = try KeepTalkingFrameTransportCrypto.openVoiceFrame(
            secret: secret,
            sessionID: sessionID,
            data: sealedEmpty
        )
        #expect(opened.isEmpty)
    }

    @Test("KeepTalkingThreadWorkspaceManager enforces quota and protects discardRunDirectory")
    func workspaceManagerQuotaAndDiscardContainment() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-ws-mgr-\(UUID().uuidString)", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let baseDir = tempRoot.appendingPathComponent("workspaces", isDirectory: true)
        let manager = KeepTalkingThreadWorkspaceManager(baseDirectory: baseDir, perThreadByteQuota: 16)
        let threadID = UUID()

        #expect(await manager.isUnderQuota(threadID: threadID))

        let wsDir = try await manager.workspace(for: threadID)
        try Data(repeating: 1, count: 8).write(to: wsDir.appendingPathComponent("small.bin"))
        #expect(await manager.isUnderQuota(threadID: threadID))

        try Data(repeating: 2, count: 64).write(to: wsDir.appendingPathComponent("big.bin"))
        #expect(!(await manager.isUnderQuota(threadID: threadID)))

        // Refuses paths outside runs/ and refuses runs/ itself, while deleting valid run dirs.
        let runDir = try await manager.makeRunDirectory()
        await manager.discardRunDirectory(outsideDir)
        #expect(FileManager.default.fileExists(atPath: outsideDir.path))

        let runsDir = runDir.deletingLastPathComponent()
        await manager.discardRunDirectory(runsDir)
        #expect(FileManager.default.fileExists(atPath: runDir.path))

        await manager.discardRunDirectory(runDir)
        #expect(!FileManager.default.fileExists(atPath: runDir.path))
    }

    @Test("State signals update cleanly on presence registry, voice session, workspace follow mode, and companion link")
    func stateSignalsUnification() async throws {
        let presence = KeepTalkingVoiceCallPresenceRegistry()
        let ctx = UUID()
        let peer = UUID()
        let me = UUID()
        #expect(presence.state.current.isEmpty)
        presence.recordStarted(contextID: ctx, nodeID: peer)
        #expect(presence.state.current[ctx]?.contains(.init(nodeID: peer)) == true)
        #expect(presence.hasJoinableCall(in: ctx, excluding: me))
        presence.recordEnded(contextID: ctx, nodeID: peer)
        #expect(presence.state.current[ctx] == nil)

        let session = KeepTalkingVoiceSession(
            config: KeepTalkingConfig(contextID: ctx, node: me),
            sendEnvelope: { _ in },
            sendDatagram: { _ in }
        )
        #expect(session.state.current == .init(isRunning: false, peers: []))
        try await session.start()
        #expect(session.state.current.isRunning)
        session.stop()
        #expect(session.state.current == .init(isRunning: false, peers: []))

        let signals = KeepTalkingClientSignals()
        #expect(signals.workspaceFollowMode.current == .free)
        signals.workspaceFollowMode.send(ifChanged: .broadcasting)
        #expect(signals.workspaceFollowMode.current == .broadcasting)

        #if os(macOS) || os(Linux)
        let link = KeepTalkingCompanionLink(socketPath: "/tmp/nonexistent-ktpp-\(UUID().uuidString).sock")
        #expect(link.state.current == .init(isAttached: false, catalogRevision: 0))
        #endif
    }
}
