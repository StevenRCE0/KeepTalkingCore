import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

private struct FakeWorkspace: KeepTalkingWorkspaceProviding {
    let manifest = KeepTalkingWorkspaceManifest(
        title: "Architecture board",
        kind: .canvas,
        schema: "excalidraw-scene"
    )
    var savedAt: Date?
    let requests: NIOLockedValueBox<[KeepTalkingWorkspaceSnapshotRequest]> = .init([])

    func snapshot(_ request: KeepTalkingWorkspaceSnapshotRequest) async throws -> KeepTalkingWorkspaceSnapshot {
        requests.withLockedValue { $0.append(request) }
        return KeepTalkingWorkspaceSnapshot(
            stats: .init(totalElements: 47, groups: 12, connections: 30, visibleElements: 8, selectedElements: 1),
            text: String(repeating: "auth -> gateway \"POST /token\"\n", count: 200),
            savedAt: savedAt
        )
    }
}

private struct UnsavedWorkspace: KeepTalkingWorkspaceProviding {
    let manifest = KeepTalkingWorkspaceManifest(title: "Canvas", kind: .canvas, schema: "excalidraw-scene")

    func snapshot(_ request: KeepTalkingWorkspaceSnapshotRequest) async throws -> KeepTalkingWorkspaceSnapshot {
        throw KeepTalkingWorkspaceError.nothingSaved(schema: manifest.schema)
    }
}

extension KeepTalkingClient {
    fileprivate func showWorkspace(_ workspace: any KeepTalkingWorkspaceProviding) async throws {
        setWorkspaceSource { _ in workspace }
        try await withKeepTalkingClient(self) { kt in
            guard try await KeepTalkingWorkspaceActuator.contextWorkspaces()(kt).isEmpty else { return }
            _ = try await KeepTalkingWorkspaceActuator.addContextWorkspace(
                schema: workspace.manifest.schema, title: workspace.manifest.title, kind: .canvas, provider: "canvas")(
                    kt)
        }
    }
}

private struct WritableWorkspace: KeepTalkingWorkspaceProviding {
    let manifest = KeepTalkingWorkspaceManifest(
        title: "Canvas", kind: .canvas, schema: "excalidraw-scene",
        mutations: ["addElement"], mutationGuide: "payload is a skeleton {type, x, y}")
    let received: NIOLockedValueBox<[KeepTalkingWorkspaceMutation]> = .init([])

    func snapshot(_ request: KeepTalkingWorkspaceSnapshotRequest) async throws -> KeepTalkingWorkspaceSnapshot {
        .init(stats: .init(totalElements: 1), text: "[A]")
    }

    func applyMutations(_ mutations: [KeepTalkingWorkspaceMutation]) async throws -> KeepTalkingWorkspaceMutationResult
    {
        received.withLockedValue { $0 += mutations }
        return .init(applied: mutations.count, failed: 0, createdElementIDs: ["new-1"])
    }
}

private actor WorkspaceScriptedModel: AIConnector {
    nonisolated let capabilities = AIConnectorCapabilities(supportsNativeToolCalling: true)
    private(set) var requests: [(messages: [AIMessage], tools: [String], configuration: AITurnConfiguration?)] = []
    var consultReply = #"{"relevant": false}"#

    func setConsultReply(_ reply: String) { consultReply = reply }

    func completeTurn(
        messages: [AIMessage],
        tools: [KeepTalkingActionToolDefinition],
        model: String,
        toolChoice: AIToolChoice?,
        stage: AIStage,
        configuration: AITurnConfiguration?,
        toolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
    ) async throws -> AITurnResult {
        requests.append((messages, tools.map(\.functionName), configuration))
        if messages.last?.content?.text.contains("Consultation —") == true {
            return AITurnResult(assistantText: consultReply, toolCalls: [])
        }
        return AITurnResult(assistantText: "Reply \(requests.count).", toolCalls: [])
    }
}

struct WorkspacePromptTests {
    private static let section = KeepTalkingWorkspaceSection(
        manifest: FakeWorkspace().manifest,
        snapshot: .init(
            stats: .init(totalElements: 47, groups: 12, connections: 30, visibleElements: 8, selectedElements: 1),
            text: "auth -> gateway \"POST /token\""
        )
    )

    @Test("a workspace section renders as its own prompt block")
    func sectionRenders() {
        let text = OrchestrationPromptFactor.workspace(
            Self.section, snapshotTool: "kt_workspace_snapshot", mutateTool: "kt_workspace_mutate"
        ).rendered
        #expect(text.hasPrefix("§ Workspace: Architecture board"))
        #expect(text.contains("Schema: excalidraw-scene."))
        #expect(text.contains("47 elements, 12 groups, 30 connections, 8 visible, 1 selected"))
        #expect(text.hasSuffix("auth -> gateway \"POST /token\""))
        #expect(text.contains("call kt_workspace_snapshot"))
        #expect(text.contains("It is read-only for you."))
        #expect(text.contains("as it is right now"))
    }

    @Test("a workspace read from its saved state says so")
    func savedSectionRenders() {
        var section = Self.section
        section.snapshot.savedAt = Date(timeIntervalSince1970: 0)
        let text = OrchestrationPromptFactor.workspace(
            section, snapshotTool: "kt_workspace_snapshot", mutateTool: "kt_workspace_mutate"
        ).rendered
        #expect(text.contains("not open on this device"))
        #expect(text.contains("1970-01-01T00:00:00Z"))
        #expect(!text.contains("right now"))
    }

    @Test("the legacy group chat puts workspaces after side notes, before the conversation context")
    func legacyPlacement() {
        let factors = OrchestrationPromptFactor.groupChat(
            tools: KeepTalkingOrchestrationActuator.promptToolNames,
            workspaces: [Self.section],
            contextTranscript: "Available actions:\n- action: X",
            currentDate: "2026-11-03 10:00",
            platform: "macOS"
        )
        let sideNotes = factors.firstIndex(of: .sideNotes([]))
        let workspace = factors.firstIndex(
            of: .workspace(Self.section, snapshotTool: "kt_workspace_snapshot", mutateTool: "kt_workspace_mutate"))
        let context = factors.firstIndex(
            of: .conversationContext(transcript: "Available actions:\n- action: X", scope: .whole)
        )
        #expect(sideNotes != nil && workspace != nil && context != nil)
        #expect(sideNotes! < workspace! && workspace! < context!)
    }

    @Test("the orchestrated group chat keeps workspaces out of the stable prompt")
    func orchestratedPlacement() {
        let factors = OrchestrationPromptFactor.groupChat(
            tools: KeepTalkingOrchestrationActuator.promptToolNames,
            workspaces: [Self.section],
            contextTranscript: "",
            currentDate: "2026-11-03 10:00",
            platform: "macOS",
            layout: .orchestrated
        )
        #expect(
            !factors.contains(
                .workspace(Self.section, snapshotTool: "kt_workspace_snapshot", mutateTool: "kt_workspace_mutate")))
    }

    @Test("a turn asks each workspace once, with its share of the budget, and leaves out what cannot be read")
    func sectionsFollowTheSource() async throws {
        try await AgentSurface.with { surface in
            let client = surface.client
            let workspace = FakeWorkspace()
            try await client.showWorkspace(workspace)

            try await withKeepTalkingClient(client) { kt in
                let sections = await KeepTalkingWorkspaceActuator.workspaceSections(
                    policy: .init(totalTokenBudget: 200))(kt)
                #expect(sections.map(\.manifest) == [workspace.manifest])
                #expect(workspace.requests.withLockedValue { $0 } == [.init(tokenBudget: 200)])

                client.setWorkspaceSource { _ in UnsavedWorkspace() }
                #expect(await KeepTalkingWorkspaceActuator.workspaceSections()(kt).isEmpty)

                client.setWorkspaceSource { _ in nil }
                #expect(await KeepTalkingWorkspaceActuator.workspaceSections()(kt).isEmpty)

                client.setWorkspaceSource { _ in workspace }
                try await KeepTalkingWorkspaceActuator.removeContextWorkspace(schema: workspace.manifest.schema)(kt)
                #expect(await KeepTalkingWorkspaceActuator.workspaceSections()(kt).isEmpty)
                #expect(await KeepTalkingWorkspaceActuator.workspaceTools()(kt).isEmpty)
            }
        }
    }

    @Test("the tools appear with a known workspace, the writer only for a writable one")
    func toolsFollowTheWorkspaces() async throws {
        try await AgentSurface.with { surface in
            let client = surface.client
            try await withKeepTalkingClient(client) { kt in
                #expect(await KeepTalkingWorkspaceActuator.workspaceTools()(kt).isEmpty)

                let readable = FakeWorkspace()
                try await client.showWorkspace(readable)
                #expect(
                    await KeepTalkingWorkspaceActuator.workspaceTools()(kt).map(\.functionName) == [
                        KeepTalkingOrchestrationActuator.workspaceSnapshotToolFunctionName
                    ])

                let writable = WritableWorkspace()
                try await client.showWorkspace(writable)
                let tools = await KeepTalkingWorkspaceActuator.workspaceTools()(kt)
                #expect(
                    tools.map(\.functionName) == [
                        KeepTalkingOrchestrationActuator.workspaceSnapshotToolFunctionName,
                        KeepTalkingOrchestrationActuator.workspaceMutateToolFunctionName,
                    ])
                #expect(tools[1].description.contains("payload is a skeleton {type, x, y}"))

                let read = await KeepTalkingWorkspaceActuator.executeWorkspaceSnapshotToolCall(
                    rawArguments: "{\"schema\":\"excalidraw-scene\",\"around\":[\"a\"]}")(kt)
                #expect(read.contains("\"text\":\"[A]\""))

                let written = await KeepTalkingWorkspaceActuator.executeWorkspaceMutateToolCall(
                    rawArguments:
                        "{\"schema\":\"excalidraw-scene\",\"mutations\":[{\"operation\":\"addElement\",\"payload\":{\"type\":\"rectangle\",\"x\":1}}]}"
                )(kt)
                #expect(written.contains("\"applied\":1"))
                #expect(written.contains("new-1"))
                let received = writable.received.withLockedValue { $0 }
                #expect(received.first?.operation == "addElement")
                #expect(received.first?.payloadJSON.contains("\"type\":\"rectangle\"") == true)

                client.setWorkspaceSource { _ in readable }
                _ = await KeepTalkingWorkspaceActuator.executeWorkspaceSnapshotToolCall(
                    rawArguments: "{\"schema\":\"excalidraw-scene\",\"around\":[\"auth\"]}")(kt)
                #expect(readable.requests.withLockedValue { $0.last?.around } == ["auth"])
                let refused = await KeepTalkingWorkspaceActuator.executeWorkspaceMutateToolCall(
                    rawArguments:
                        "{\"schema\":\"excalidraw-scene\",\"mutations\":[{\"operation\":\"addElement\",\"payload\":{}}]}"
                )(kt)
                #expect(refused.contains("\"ok\":false"))
            }
        }
    }

    @Test(
        "a big workspace is read by a consult over its snapshot; the collector gets the findings, a small one the snapshot"
    )
    func workspaceConsult() async throws {
        let model = WorkspaceScriptedModel()
        try await AgentSurface.with(aiConnector: model) { surface in
            let client = surface.client
            var strategy = KeepTalkingOrchestrationStrategy.orchestrated
            strategy.consultsStoredThreads = false
            let agent = KeepTalkingAgentConfiguration(
                main: .init(connector: model, model: "test"), orchestrationStrategy: strategy)

            let big = FakeWorkspace()
            try await client.showWorkspace(big)
            let text = try await big.snapshot(.init(tokenBudget: 4000)).text
            await model.setConsultReply(
                #"{"relevant": true, "facts": ["[Auth Service] issues tokens to [API Gateway]"], "elements": ["auth", "gateway"]}"#
            )
            try await withKeepTalkingClient(client) { kt in
                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "what talks to the gateway?", in: surface.contextID, agent: agent)(kt)

                let consults = await model.requests.filter { $0.configuration?.telemetry?.role == .consult }
                #expect(consults.count == 1)
                let prefix = consults.first?.messages.prefix(2) ?? []
                #expect(prefix.last?.content?.text == text)
                #expect(prefix.last?.cacheBoundary == .durable)
                #expect(consults.first?.tools.isEmpty == true)
                #expect(consults.first?.messages.last?.content?.text.contains("Consultation —") == true)

                let collector = await model.requests.last { $0.configuration?.telemetry?.role == .collector }
                let trailing = collector?.messages.last?.content?.text ?? ""
                #expect(trailing.contains("§ Workspace: Architecture board"))
                #expect(trailing.contains("- [Auth Service] issues tokens to [API Gateway]"))
                #expect(trailing.contains("Elements concerned: auth, gateway"))
                #expect(!trailing.contains("POST /token"))
                #expect(trailing.contains("kt_workspace_snapshot"))

                try await client.showWorkspace(WritableWorkspace())
                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "and now?", in: surface.contextID, agent: agent)(kt)
                #expect(await model.requests.filter { $0.configuration?.telemetry?.role == .consult }.count == 1)
                let main = await model.requests.last
                #expect(main?.configuration?.telemetry?.role == .main)
                let inline = main?.messages.last?.content?.text ?? ""
                #expect(inline.contains("§ Workspace: Canvas") && inline.hasSuffix("[A]"))
            }
        }
    }

    @Test("a payload's resourceHandle reaches the workspace as the attachment inlined")
    func resourceHandlesInline() async throws {
        try await AgentSurface.with { surface in
            let client = surface.client
            let bytes = Data("not really a png".utf8)
            let blobID = try await KeepTalkingTransferActuator.storeBlob(
                bytes, mimeType: "image/png", pathExtension: "png", blobStore: client.blobStore)(surface.store.database)
            let image = KeepTalkingContextAttachment(
                id: UUID(), context: surface.context, sender: .node(node: surface.nodeID), blobID: blobID,
                filename: "diagram.png", mimeType: "image/png", byteCount: bytes.count, metadata: .init())
            let note = KeepTalkingContextAttachment(
                id: UUID(), context: surface.context, sender: .node(node: surface.nodeID), blobID: blobID,
                filename: "notes.txt", mimeType: "text/plain", byteCount: bytes.count, metadata: .init())
            try await image.save(on: surface.store.database)
            try await note.save(on: surface.store.database)
            let imageHandle = KTResourceManifest.agentHandle(kind: .attachment, id: try image.requireID())
            let noteHandle = KTResourceManifest.agentHandle(kind: .attachment, id: try note.requireID())

            let writable = WritableWorkspace()
            try await client.showWorkspace(writable)
            try await withKeepTalkingClient(client) { kt in
                let written = await KeepTalkingWorkspaceActuator.executeWorkspaceMutateToolCall(
                    rawArguments: """
                        {"schema":"excalidraw-scene","mutations":[
                          {"operation":"addImage","payload":{"resourceHandle":"\(imageHandle)","x":10,"y":20}},
                          {"operation":"addImage","payload":{"resourceHandle":"\(noteHandle)","x":0,"y":0}},
                          {"operation":"addImage","payload":{"resourceHandle":"KT_ATTACHMENT_NOPE","x":0,"y":0}}
                        ]}
                        """)(kt)
                #expect(written.contains("\"applied\":1"))
                #expect(written.contains("\"failed\":2"))
                #expect(written.contains("only images"))
                #expect(written.contains("No attachment KT_ATTACHMENT_NOPE"))

                let received = writable.received.withLockedValue { $0 }
                #expect(received.count == 1)
                let payload = try #require(
                    try JSONSerialization.jsonObject(with: Data(received[0].payloadJSON.utf8)) as? [String: Any])
                #expect(payload["resourceHandle"] == nil)
                let resource = try #require(payload["resource"] as? [String: Any])
                #expect(resource["id"] as? String == image.id?.uuidString.lowercased())
                #expect(resource["name"] as? String == "diagram.png")
                #expect(resource["mimeType"] as? String == "image/png")
                #expect(resource["dataURL"] as? String == "data:image/png;base64,\(bytes.base64EncodedString())")
                #expect(payload["x"] as? Int == 10)
                let held = try await KeepTalkingWorkspaceActuator.workspaceResources(schema: "excalidraw-scene")(kt)
                #expect(held.map(\.resourceID) == [try image.requireID()])
            }
        }
    }
}
