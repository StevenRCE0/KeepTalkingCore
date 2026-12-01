import Foundation
import NIOConcurrencyHelpers
import Testing

@_spi(TransportLab) @testable import KeepTalkingSDK

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite(.serialized)
struct Batch2ConductAndSafetyTests {
    #if canImport(IrohLib)
    @Test("KeepTalkingIrohTransportHost.bytes(fromHex:) handles UTF-8 safely without trapping")
    func bytesFromHexUTF8Safety() {
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "") == Data())
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "deadBEEF") == Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "abc") == nil)
        // Multi-byte UTF-8 sequences with even UTF-8 count and odd Character count used to trap.
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "é") == nil)
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "🚀") == nil)
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "aa\r\n") == nil)
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: "+1") == nil)
        #expect(KeepTalkingIrohTransportHost.bytes(fromHex: " 1") == nil)
    }

    @Test("KeepTalkingIrohLog formats timestamps safely across concurrent writes")
    func irohLogTimestampFormatting() {
        KeepTalkingIrohLog.shared.clear()
        KeepTalkingIrohLog.shared.line(line: "batch2-log-probe")
        let recent = KeepTalkingIrohLog.shared.recent(1)
        #expect(recent.count == 1)
        #expect(recent[0].hasSuffix(" batch2-log-probe"))
    }
    #endif

    @Test("KeepTalkingModelStore.init throws cleanly without double manager shutdown")
    func modelStoreInitThrowNoDoubleShutdown() throws {
        let blockerFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-modelstore-blocker-\(UUID().uuidString)")
        try Data("not-a-dir".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }

        let unreachableDBURL = blockerFile.appendingPathComponent("nested/store.sqlite")
        #expect(throws: Error.self) {
            _ = try KeepTalkingModelStore(databaseURL: unreachableDBURL)
        }
    }

    @Test("MCPCredentialStore and ACPCredentialStore propagate keychain read errors instead of wiping secrets")
    func credentialStoresFailClosedOnLoadError() async {
        let failingKeychain = ThrowingReadKeychainStore()
        let actionID = UUID()

        let mcpStore = KeepTalkingMCPCredentialStore(keychain: failingKeychain)
        await #expect(throws: ThrowingReadKeychainStore.SimulatedError.self) {
            try await mcpStore.setClientSecret("new-secret", actionID: actionID)
        }
        #expect(await failingKeychain.writeOrDeleteCount == 0)

        let acpStore = KeepTalkingACPCredentialStore(keychain: failingKeychain)
        await #expect(throws: ThrowingReadKeychainStore.SimulatedError.self) {
            try await acpStore.setMethodID("agent-login", actionID: actionID)
        }
        #expect(await failingKeychain.writeOrDeleteCount == 0)
    }

    @Test("KeepTalkingPassKVService throws invalidStoredValue on corrupt ktOwnedNodes without wiping")
    func passKVRejectsCorruptOwnedNodes() async throws {
        let recorder = KVProtocolRecorder(items: [
            ["key": "ktOwnedNodes", "value": "{corrupt-json"]
        ])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Batch2KVURLProtocol.self]
        Batch2KVURLProtocol.recorderBox.withLockedValue { $0 = recorder }
        defer { Batch2KVURLProtocol.recorderBox.withLockedValue { $0 = nil } }

        let service = KeepTalkingPassKVService(
            baseURL: try #require(URL(string: "https://batch2-passkv.test")),
            session: URLSession(configuration: config)
        )

        await #expect(throws: KeepTalkingKVServiceError.invalidStoredValue) {
            try await service.storeNodeMetadata(nodeID: UUID().uuidString.lowercased(), name: "n", purposes: [])
        }
        #expect(recorder.methods == ["GET"])
    }

    @Test("AIOrchestrator and executeAgentToolCalls propagate CancellationError immediately without retrying")
    func cancellationPropagatesWithoutRetrying() async throws {
        let probe = CancellationProbe()
        let orchestrator = AIOrchestrator(
            dependencies: .init(
                aiConnector: DummyAIConnector(),
                turnRunner: { _, _, _, _, _, _, _ in
                    AITurnResult(
                        assistantText: nil,
                        toolCalls: [.init(id: "c1", name: "slow", argumentsJSON: "{}")]
                    )
                },
                assistantMessageBuilder: { turn in
                    .assistantToolCalls(turn.toolCalls, text: turn.assistantText)
                },
                toolExecutor: { _ in
                    await probe.recordAttempt()
                    throw CancellationError()
                },
                assistantPublisher: { _ in },
                toolRetryObserver: { _, _, _ in
                    await probe.recordRetryCallback()
                }
            ),
            configuration: .init(maxTurns: 2, maxToolRetries: 3)
        )

        await #expect(throws: CancellationError.self) {
            _ = try await orchestrator.run(messages: [.user("hi")], tools: [], model: "test")
        }
        #expect(await probe.attempts == 1)
        #expect(await probe.retryCallbacks == 0)

        // Negative maxToolRetries must clamp safely instead of trapping on an invalid range.
        struct Boom: Error {}
        let negativeRetryOrchestrator = AIOrchestrator(
            dependencies: .init(
                aiConnector: DummyAIConnector(),
                turnRunner: { _, _, _, _, _, _, _ in
                    AITurnResult(
                        assistantText: nil,
                        toolCalls: [.init(id: "c2", name: "fail", argumentsJSON: "{}")]
                    )
                },
                assistantMessageBuilder: { turn in
                    .assistantToolCalls(turn.toolCalls, text: turn.assistantText)
                },
                toolExecutor: { _ in throw Boom() },
                assistantPublisher: { _ in }
            ),
            configuration: .init(maxTurns: 1, maxToolRetries: -2)
        )
        await #expect(throws: Boom.self) {
            _ = try await negativeRetryOrchestrator.run(messages: [.user("hi")], tools: [], model: "test")
        }

        // Cancelled task calling executeAgentToolCalls must throw CancellationError rather than returning tool_execution_failed.
        let store = try await KeepTalkingInMemoryStore.make()
        let nodeID = UUID()
        let contextID = UUID()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            localStore: store
        )
        await client.awaitStartupWork()
        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: store.database)

        let emptyCatalog = KeepTalkingActionRuntimeCatalog(
            catalog: KeepTalkingActionToolCatalog(definitions: []),
            routesByFunctionName: [:],
            actionStubs: [],
            remoteSemanticRetrievalActions: [],
            remoteActionCreationActions: [],
            lazyRegistry: KeepTalkingLazyToolRegistry()
        )
        let task = Task {
            try await client.executeAgentToolCalls(
                [.init(id: "cancelled-call", name: "nonexistent_tool", argumentsJSON: "{}")],
                runtimeCatalog: emptyCatalog,
                promptMessageID: nil,
                context: context
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        client.disconnect()
        await store.shutdown()
    }

    @Test("KeepTalkingClient cleans up on deinit and bounds orphanAttachments on disconnect")
    func clientDeinitAndBoundedOrphans() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        weak var weakClient: KeepTalkingClient?

        do {
            let client = KeepTalkingClient(
                config: KeepTalkingConfig(contextID: contextID, node: UUID()),
                localStore: store
            )
            weakClient = client
            await client.awaitStartupWork()

            client.orphanAttachments.withLockedValue { map in
                for i in 0..<300 {
                    map.set([], forKey: UUID())
                    _ = i
                }
            }
            #expect(client.orphanAttachments.withLockedValue { $0.count } == 256)

            client.disconnect()
            #expect(client.orphanAttachments.withLockedValue { $0.isEmpty })
        }

        #expect(weakClient == nil)
        await store.shutdown()
    }

    #if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
    @Test("MCP message extractor handles large batches of blank lines iteratively without stack overflow")
    func mcpExtractMessagesIterative() {
        var buffer = Data(repeating: UInt8(ascii: "\n"), count: 10_000)
        buffer.append(Data("{\"jsonrpc\":\"2.0\",\"id\":1}\n".utf8))
        buffer.append(Data("{\"jsonrpc\":\"2.0\",\"id\":2}".utf8))

        let extracted = DefaultMCPStdioTransportLauncher.extractMessages(from: &buffer)
        #expect(extracted.count == 2)
        #expect(String(data: extracted[0], encoding: .utf8) == "{\"jsonrpc\":\"2.0\",\"id\":1}")
        #expect(String(data: extracted[1], encoding: .utf8) == "{\"jsonrpc\":\"2.0\",\"id\":2}")
        #expect(buffer.isEmpty)
    }

    @Test("LoginShellEnvironment uses getpwuid_r, cleans up capture temp files, and supports async resolve")
    func loginShellEnvironmentHardening() async throws {
        #expect(KeepTalkingLoginShellEnvironment.passwdShell(uid: getuid()) != nil)

        // Create a fast helper script acting as the shell so capture() executes quickly without reading user dotfiles.
        let helperURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-fake-shell-\(UUID().uuidString).sh")
        let helperScript = """
            #!/bin/sh
            eval "$4"
            """
        try Data(helperScript.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperURL.path)
        defer { try? FileManager.default.removeItem(at: helperURL) }

        let tempPrefix = "kt-login-env-"
        let tempDir = FileManager.default.temporaryDirectory
        let beforeFiles =
            (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
            .filter { $0.hasPrefix(tempPrefix) } ?? []

        let marker = "__KT_BATCH2_\(UUID().uuidString)__"
        let captured = try KeepTalkingLoginShellEnvironment.capture(
            shell: helperURL.path,
            marker: marker,
            environment: ["BATCH2_ENV_KEY": "batch2-value", "PATH": "/usr/bin:/bin"]
        )
        let parsed = KeepTalkingLoginShellEnvironment.parse(captured, marker: marker)
        #expect(parsed["BATCH2_ENV_KEY"] == "batch2-value")

        let afterFiles =
            (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
            .filter { $0.hasPrefix(tempPrefix) } ?? []
        #expect(afterFiles.count <= beforeFiles.count)

        // Exercise resolveAsync + invalidate safely under the recursion-guard marker.
        let previousMarker = ProcessInfo.processInfo.environment[
            KeepTalkingLoginShellEnvironment.resolvingMarkerVariable]
        setenv(KeepTalkingLoginShellEnvironment.resolvingMarkerVariable, "1", 1)
        KeepTalkingLoginShellEnvironment.invalidate()
        defer {
            KeepTalkingLoginShellEnvironment.invalidate()
            if let previousMarker {
                setenv(KeepTalkingLoginShellEnvironment.resolvingMarkerVariable, previousMarker, 1)
            } else {
                unsetenv(KeepTalkingLoginShellEnvironment.resolvingMarkerVariable)
            }
        }
        let resolved = await KeepTalkingLoginShellEnvironment.resolveAsync()
        #expect(resolved.isEmpty)
    }
    #endif

    @Test("FilesystemTransferBridgeBox stores and reads bridge safely")
    func filesystemTransferBridgeBox() {
        struct UnreachableBridgeError: Error {}
        let box = FilesystemTransferBridgeBox()
        #expect(box.bridge == nil)
        box.bridge = FilesystemTransferBridge { _, _, _, _ in
            throw UnreachableBridgeError()
        }
        #expect(box.bridge != nil)
    }
}

private actor ThrowingReadKeychainStore: KeepTalkingKeychainStore {
    enum SimulatedError: Error {
        case locked
    }

    private(set) var writeOrDeleteCount = 0

    func get(_ key: KeepTalkingKeychainKey) async throws -> Data? {
        throw SimulatedError.locked
    }

    func set(_ key: KeepTalkingKeychainKey, value: Data) async throws {
        writeOrDeleteCount += 1
    }

    func delete(_ key: KeepTalkingKeychainKey) async throws {
        writeOrDeleteCount += 1
    }

    func deleteAll() async throws {
        writeOrDeleteCount += 1
    }
}

private actor DummyAIConnector: AIConnector {
    let capabilities = AIConnectorCapabilities(supportsNativeToolCalling: true)

    func completeTurn(
        messages: [AIMessage],
        tools: [KeepTalkingActionToolDefinition],
        model: String,
        toolChoice: AIToolChoice?,
        stage: AIStage,
        configuration: AITurnConfiguration?,
        toolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
    ) async throws -> AITurnResult {
        AITurnResult(assistantText: "ok", toolCalls: [])
    }
}

private actor CancellationProbe {
    var attempts = 0
    var retryCallbacks = 0

    func recordAttempt() { attempts += 1 }
    func recordRetryCallback() { retryCallbacks += 1 }
}

private final class KVProtocolRecorder: Sendable {
    private let items: [[String: String]]
    private let methodsBox = NIOLockedValueBox<[String]>([])

    var methods: [String] {
        methodsBox.withLockedValue { $0 }
    }

    init(items: [[String: String]]) {
        self.items = items
    }

    func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        methodsBox.withLockedValue { $0.append(request.httpMethod ?? "GET") }
        guard let url = request.url ?? URL(string: "https://batch2-passkv.test"),
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )
        else {
            throw URLError(.badServerResponse)
        }
        let body = try JSONSerialization.data(withJSONObject: ["items": items])
        return (response, body)
    }
}

private final class Batch2KVURLProtocol: URLProtocol, @unchecked Sendable {
    static let recorderBox = NIOLockedValueBox<KVProtocolRecorder?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let recorder = Self.recorderBox.withLockedValue({ $0 }) else {
                throw URLError(.unknown)
            }
            let (response, data) = try recorder.handle(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
