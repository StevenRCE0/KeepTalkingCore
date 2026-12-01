import Crypto
import Foundation
import MCP
import Testing

@testable import KeepTalkingSDK

@Suite(.serialized)
struct Batch3LogicFixupsTests {

    // MARK: - Helpers

    private actor InvocationCounter {
        private(set) var count = 0

        func increment() {
            count += 1
        }
    }

    private final class TrackingBool: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false

        func setTrue() {
            lock.lock()
            flag = true
            lock.unlock()
        }

        var value: Bool {
            lock.lock()
            let current = flag
            lock.unlock()
            return current
        }
    }

    private final class DelayedPreviewFetcher: KeepTalkingLinkPreviewFetching {
        let calls = InvocationCounter()
        let delay: Duration

        init(delay: Duration) {
            self.delay = delay
        }

        func preview(for url: URL) async -> KeepTalkingFetchedLinkPreview? {
            await calls.increment()
            try? await Task.sleep(for: delay)
            return KeepTalkingFetchedLinkPreview(
                metadata: KeepTalkingLinkMetadata(title: url.host)
            )
        }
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
            // Simulate a connector that natively ran a tool call (with a bogus
            // tool name that would throw if SkillManager re-ran it) and returned
            // the final assistant response.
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

    private func makeRemoteBlockingFixture(
        blockingAuthorisation: Bool
    ) async throws -> (
        client: KeepTalkingClient,
        context: KeepTalkingContext,
        request: KeepTalkingActionCallRequest
    ) {
        let store = try await KeepTalkingInMemoryStore.make()
        let owner = KeepTalkingNode(id: UUID())
        let remoteCaller = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await owner.save(on: store.database)
        try await remoteCaller.save(on: store.database)
        try await context.save(on: store.database)

        let relation = try KeepTalkingNodeRelation(
            from: owner,
            to: remoteCaller,
            relationship: .trusted([context])
        )
        try await relation.save(on: store.database)

        let bundle = KeepTalkingPrimitiveBundle(
            name: "open-with-url",
            indexDescription: "Open a URL",
            action: .openWithURL
        )
        let action = KeepTalkingAction(
            payload: .primitive(bundle),
            remoteAuthorisable: true,
            blockingAuthorisation: blockingAuthorisation
        )
        let ownerID = try owner.requireID()
        let callerID = try remoteCaller.requireID()
        let contextID = try context.requireID()

        action.$node.id = ownerID
        action.descriptor = KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: "Open a URL"),
            object: nil
        )
        try await action.save(on: store.database)

        let approval = try KeepTalkingNodeRelationActionRelation(
            relation: relation,
            action: action,
            approvingContext: .contexts([context]),
            permission: .all
        )
        try await approval.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: ownerID),
            localStore: store
        )
        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: callerID,
            targetNodeID: ownerID,
            call: KeepTalkingActionCall(
                action: try #require(action.id),
                arguments: [:]
            )
        )
        return (client, context, request)
    }

    // MARK: - Remote blockingAuthorisation & pre-arrival cancel

    @Test("remote caller on blockingAuthorisation == true fails closed without handler or continuation")
    func remoteBlockingAuthorisationFailsClosed() async throws {
        let fixture = try await makeRemoteBlockingFixture(blockingAuthorisation: true)

        let result = await fixture.client.executeActionCallRequest(
            fixture.request,
            context: fixture.context
        )
        #expect(result.isError == true)
        #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") == true)
    }

    @Test("approvedByContinuation bypasses interactive approval handler prompt safely")
    func approvedByContinuationSkipsApprovalHandler() async throws {
        let fixture = try await makeRemoteBlockingFixture(blockingAuthorisation: true)
        let handlerInvoked = TrackingBool()
        fixture.client.setActionApprovalHandler { _, _, _ in
            handlerInvoked.setTrue()
            return false
        }

        let result = await fixture.client.executeActionCallRequest(
            fixture.request,
            context: fixture.context,
            approvedByContinuation: true
        )
        #expect(!handlerInvoked.value)
        // Passes authorization gate and fails later inside PrimitiveActionManager on missing URL.
        #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") != true)
    }

    @Test("pre-arrival cancel request short-circuits subsequent incoming action call atomically")
    func preArrivalCancelShortCircuitsExecution() async throws {
        let fixture = try await makeRemoteBlockingFixture(blockingAuthorisation: true)
        let handlerInvoked = TrackingBool()
        fixture.client.setActionApprovalHandler { _, _, _ in
            handlerInvoked.setTrue()
            return true
        }

        let cancelRequest = KeepTalkingActionCallRequest(
            contextID: fixture.request.contextID,
            callerNodeID: fixture.request.callerNodeID,
            targetNodeID: fixture.request.targetNodeID,
            call: KeepTalkingActionCall(
                action: KeepTalkingClient.cancelActionID,
                arguments: [
                    "target_request_id": .string(fixture.request.id.uuidString.lowercased())
                ]
            )
        )
        let cancelAck = fixture.client.handleIncomingCancelRequest(cancelRequest)
        #expect(cancelAck.isError == false)

        // No transport is attached so sending the result throws, but pre-arrival
        // finalization must have recorded the cancelled result without running the action.
        do {
            try await fixture.client.handleIncomingActionCallRequest(fixture.request)
        } catch {}

        #expect(!handlerInvoked.value)
        let cached = fixture.client.actionCallState.withLockedValue {
            $0.completedIncoming[fixture.request.id]
        }
        #expect(cached?.isError == true)
        #expect(cached?.errorMessage == "cancelled")
    }

    // MARK: - SeatbeltSandbox & ScopeResolver

    #if os(macOS)
    @Test("SeatbeltSandbox.apply throws invalidProfile on empty or invalid UTF-8 payload")
    func seatbeltThrowsOnInvalidProfile() throws {
        let sandbox = SeatbeltSandbox()
        let descriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(
                description: "Run",
                verbs: [.read]
            ),
            directories: ["work": URL(fileURLWithPath: "/tmp")]
        )

        let emptyPolicy = KTSandboxPolicy(descriptor: descriptor, platformPayload: Data())
        let processA = Process()
        #expect(throws: SeatbeltSandboxError.invalidProfile) {
            try sandbox.apply(policy: emptyPolicy, to: processA)
        }

        let invalidUTF8Policy = KTSandboxPolicy(
            descriptor: descriptor,
            platformPayload: Data([0xFF, 0xFE, 0xFD])
        )
        let processB = Process()
        #expect(throws: SeatbeltSandboxError.invalidProfile) {
            try sandbox.apply(policy: invalidUTF8Policy, to: processB)
        }
    }

    @Test("SeatbeltSandbox compiles without bare mach-lookup and canonicalizes /tmp")
    func seatbeltScopesMachLookupAndCanonicalizesPaths() throws {
        let sandbox = SeatbeltSandbox()
        let toolURL = URL(fileURLWithPath: "/tmp/kt-seatbelt-cmd-\(UUID().uuidString)")
        try Data("#!/bin/sh\n".utf8).write(to: toolURL)
        defer { try? FileManager.default.removeItem(at: toolURL) }

        let readOnlyDescriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(
                description: "Read workspace",
                verbs: [.read, .execute]
            ),
            object: KeepTalkingActionResourceWithDescription(
                description: "Tool",
                resource: .command([[toolURL.path]])
            ),
            directories: ["work": URL(fileURLWithPath: "/tmp")]
        )
        let readPolicy = try sandbox.compilePolicy(descriptor: readOnlyDescriptor)
        let readProfile = String(decoding: readPolicy.platformPayload, as: UTF8.self)

        #expect(!readProfile.contains("(allow mach-lookup)\n"))
        #expect(!readProfile.contains("com.apple.dnssd.service"))
        #expect(readProfile.contains("\"/private/tmp/\(toolURL.lastPathComponent)\""))
        #expect(readProfile.contains("\"/private/tmp\""))

        let networkDescriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(
                description: "Network tool",
                verbs: [.read, .network]
            ),
            directories: ["work": URL(fileURLWithPath: "/tmp")]
        )
        let networkPolicy = try sandbox.compilePolicy(descriptor: networkDescriptor)
        let networkProfile = String(decoding: networkPolicy.platformPayload, as: UTF8.self)
        #expect(networkProfile.contains("com.apple.dnssd.service"))
    }

    @Test("ScopeResolver keeps arbitrary slash-prefixed skill params in env and preserves additionalResources")
    func scopeResolverSkillParamsAndMergedResources() throws {
        let skillBundle = KeepTalkingSkillBundle(
            name: "api-skill",
            indexDescription: "Calls API endpoint",
            directory: URL(fileURLWithPath: "/tmp/kt-skill-dir"),
            parameters: [
                "api_route": "/v1/messages",
                "output_dir": "/tmp/kt-skill-out",
                "entry_file": "/tmp/kt-skill-entry.py",
                "root_slash": "/",
            ],
            requiredDirectories: ["output_dir", "root_slash"],
            requiredFiles: ["entry_file"]
        )
        let skillAction = KeepTalkingAction(
            payload: .skill(skillBundle),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
        skillAction.descriptor = nil

        let implicit = try #require(ScopeResolver.implicitDescriptor(for: skillAction))
        #expect(implicit.environment?["api_route"] == "/v1/messages")
        #expect(implicit.environment?["root_slash"] == "/")
        #expect(implicit.environment?["output_dir"] == nil)
        #expect(implicit.environment?["entry_file"] == nil)
        #expect(implicit.directories?["output_dir"]?.path == "/tmp/kt-skill-out")
        #expect(implicit.directories?["api_route"] == nil)
        #expect(implicit.directories?["root_slash"] == nil)

        // Merged additional grants preserve .urls, .command, directories, directions, and env.
        let fsAction = KeepTalkingAction(
            payload: .filesystem(KeepTalkingFilesystemBundle(rootPath: "/tmp/kt-fs-root")),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
        fsAction.descriptor = nil

        let targetURL = try #require(URL(string: "https://api.example.com"))
        let extraGrant = KeepTalkingActionGrant(
            descriptor: KeepTalkingActionDescriptor(
                action: KeepTalkingActionWithDescription(
                    description: "Fetch",
                    verbs: [.read, .network, .execute]
                ),
                object: KeepTalkingActionResourceWithDescription(
                    description: "Endpoint",
                    resource: .urls([targetURL])
                ),
                environment: ["GRANT_TOKEN": "secret-val"],
                directories: ["cache": URL(fileURLWithPath: "/tmp/kt-grant-cache")],
                directoryDirections: ["cache": .output],
                additionalResources: [.command([["/usr/bin/true"]])]
            ),
            duration: .session,
            grantedByNodeID: UUID()
        )
        let resolved = ScopeResolver.resolvedDescriptor(
            for: fsAction,
            additionalGrants: [extraGrant],
            callerScope: .all
        )
        #expect(resolved.environment?["GRANT_TOKEN"] == "secret-val")
        #expect(resolved.directories?["cache"]?.path == "/tmp/kt-grant-cache")
        #expect(resolved.directoryDirections?["cache"] == .output)
        let extras = resolved.additionalResources ?? []
        let hasURLResource = extras.contains {
            if case .urls(let urls) = $0 { return urls.contains(targetURL) }
            return false
        }
        let hasCommandResource = extras.contains {
            if case .command(let cmds) = $0 { return cmds.contains(["/usr/bin/true"]) }
            return false
        }
        #expect(hasURLResource)
        #expect(hasCommandResource)
    }
    #endif

    // MARK: - KeepTalkingPreviewCrypto

    @Test("KeepTalkingPreviewCrypto uses ktenc:v2 HKDF, fails closed, and decodes v1")
    func previewCryptoRoundTripAndValidation() throws {
        let secret = Data("non-aes-sized-secret".utf8)
        let ciphertext = try KeepTalkingPreviewCrypto.encryptString("hello-preview", secret: secret)
        #expect(ciphertext.hasPrefix(KeepTalkingPreviewCrypto.encryptedPayloadPrefix))
        #expect(try KeepTalkingPreviewCrypto.decryptStringIfNeeded(ciphertext, secret: secret) == "hello-preview")

        #expect(throws: KeepTalkingPreviewCryptoError.emptySecret) {
            _ = try KeepTalkingPreviewCrypto.encryptString("hello", secret: Data())
        }
        #expect(throws: KeepTalkingPreviewCryptoError.invalidCiphertext) {
            _ = try KeepTalkingPreviewCrypto.decryptStringIfNeeded(
                KeepTalkingPreviewCrypto.encryptedPayloadPrefix + "not!valid!base64",
                secret: secret
            )
        }

        // Legacy ktenc:v1 decryption with 32-byte key still succeeds, and wrong key length throws.
        let legacyKeyBytes = Data((0..<32).map { UInt8($0) })
        let legacySealed = try AES.GCM.seal(
            Data("legacy-secret-text".utf8),
            using: SymmetricKey(data: legacyKeyBytes)
        )
        let legacyCombined = try #require(legacySealed.combined)
        let legacyPayload =
            KeepTalkingPreviewCrypto.legacyEncryptedPayloadPrefix
            + legacyCombined.base64EncodedString()

        #expect(
            try KeepTalkingPreviewCrypto.decryptStringIfNeeded(legacyPayload, secret: legacyKeyBytes)
                == "legacy-secret-text"
        )
        #expect(throws: KeepTalkingPreviewCryptoError.invalidKeySize) {
            _ = try KeepTalkingPreviewCrypto.decryptStringIfNeeded(
                legacyPayload,
                secret: Data("short".utf8)
            )
        }
    }

    // MARK: - KeepTalkingLinkPreviewCache cancellation

    @Test("KeepTalkingLinkPreviewCache returns nil immediately on cancelled waiter while sharing fetch")
    func linkPreviewCacheCancelledWaiterUnblocks() async throws {
        let upstream = DelayedPreviewFetcher(delay: .milliseconds(300))
        let cache = KeepTalkingLinkPreviewCache(wrapping: upstream)
        let url = try #require(URL(string: "https://example.com/batch3"))

        let patient = Task { await cache.preview(for: url) }
        let impatient = Task { await cache.preview(for: url) }

        try await Task.sleep(for: .milliseconds(25))
        impatient.cancel()

        // Impatient waiter must return nil promptly instead of hanging for 300ms.
        let cancelledValue = await impatient.value
        #expect(cancelledValue == nil)

        let patientValue = await patient.value
        #expect(patientValue?.metadata.title == "example.com")
        #expect(await upstream.calls.count == 1)
    }

    // MARK: - SkillManager native tool execution

    #if os(macOS)
    @Test("SkillManager.callAction breaks after one turn when turn.toolsExecutedNatively is true")
    func skillManagerSkipsDuplicateToolExecution() async throws {
        let skillDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-batch3-skill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: skillDir) }
        try "---\nname: test-skill\ndescription: batch3\n---\nBody\n".write(
            to: skillDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )

        let bundle = KeepTalkingSkillBundle(
            name: "test-skill",
            indexDescription: "Test skill",
            directory: skillDir
        )
        let action = KeepTalkingAction(
            id: UUID(),
            payload: .skill(bundle),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
        let manager = SkillManager(
            nodeConfig: KeepTalkingConfig(contextID: UUID(), node: UUID()),
            scriptExecutor: nil
        )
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

    // MARK: - AgentCoordinator & NodeStatusEnvelope

    @Test("AgentCoordinator.cancelSuspended clears suspended snapshot and emits signal")
    func agentCoordinatorCancelSuspendedEmits() async {
        let coordinator = AgentCoordinator()
        let contextID = UUID()
        let agentTurnID = UUID()
        let runID = UUID()

        await coordinator.enqueue(
            id: runID,
            contextID: contextID,
            agentTurnID: agentTurnID,
            promptPreview: "suspended-run",
            work: {
                _ = try await coordinator.awaitContinuation(
                    continuationID: UUID(),
                    agentTurnID: agentTurnID,
                    contextID: contextID
                )
            }
        )

        var sawSuspended = false
        for _ in 0..<100 {
            if coordinator.runs.current.contains(where: { $0.id == runID && $0.state == .suspended }) {
                sawSuspended = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(sawSuspended)

        await coordinator.cancelSuspended(agentTurnID: agentTurnID)
        #expect(coordinator.runs.current.isEmpty)
    }

    @Test("KeepTalkingNodeStatus carries matching transportContextID")
    func nodeStatusTransportContextID() {
        let contextID = UUID()
        let status = KeepTalkingNodeStatus(
            node: KeepTalkingNode(id: UUID()),
            contextID: contextID,
            nodeRelations: []
        )
        #expect(status.transportContextID == contextID)
    }
}
