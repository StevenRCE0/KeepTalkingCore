import Foundation
import Testing

@testable import KeepTalkingSDK

struct ActionCallRowTests {
    private let stubs = ["Calendar", "Notes"].map {
        KeepTalkingActionStub(
            actionID: UUID(), ownerNodeID: UUID(), name: $0, kind: .primitive, description: "",
            supportsWakeAssist: false, isCurrentNode: false)
    }

    private var catalog: KeepTalkingActionRuntimeCatalog {
        KeepTalkingActionRuntimeCatalog(
            catalog: .init(definitions: []), routesByFunctionName: [:], actionStubs: stubs,
            remoteSemanticRetrievalActions: [], remoteActionCreationActions: [],
            lazyRegistry: KeepTalkingLazyToolRegistry())
    }

    private func call(_ token: String) -> AIToolCall {
        AIToolCall(
            id: UUID().uuidString, name: KeepTalkingOrchestrationActuator.runActionToolFunctionName,
            argumentsJSON: #"{"action_id": "\#(token)", "task": "Look"}"#)
    }

    private func rows(_ calls: [AIToolCall]) -> [KeepTalkingContextMessage.MessageType] {
        let catalog = catalog
        return AIOrchestrator.toolHints(
            for: calls, stage: .execution, toolNameResolver: { $0.name },
            toolHintResolver: {
                KeepTalkingOrchestrationActuator.publishedToolHint(for: $0, stage: $1, runtimeCatalog: catalog)
            }
        ).map(\.1)
    }

    private func row(_ stub: KeepTalkingActionStub) -> KeepTalkingContextMessage.MessageType {
        .intermediate(
            hint: "Inspecting", targetNodeID: stub.ownerNodeID, actionID: stub.actionID, actionName: stub.name)
    }

    @Test("a call's row names its action and node, whether the agent wrote the word name or the UUID")
    func namesTheAction() {
        #expect(rows([call(stubs[0].actionID.friendlyNameToken)]) == [row(stubs[0])])
        #expect(rows([call(stubs[1].actionID.uuidString)]) == [row(stubs[1])])
    }

    @Test("calls made together each have a row")
    func rowPerCall() {
        #expect(rows(stubs.map { call($0.actionID.friendlyNameToken) }) == stubs.map(row))
    }

    @Test("a call to no known action names none")
    func unknownAction() {
        #expect(
            rows([call("no-such-action")])
                == [.intermediate(hint: "Inspecting", targetNodeID: nil, actionID: nil, actionName: nil)])
    }
}
