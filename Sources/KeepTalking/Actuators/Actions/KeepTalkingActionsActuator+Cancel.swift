import Foundation
import MCP

extension KeepTalkingActionsActuator {
    static let cancelActionID = UUID(uuidString: "00000000-0000-0000-0000-000000434E4C")!

    static func actionCallCancelledResult(
        _ request: KeepTalkingActionCallRequest
    ) -> KeepTalkingActionCallResult {
        KeepTalkingActionCallResult(
            requestID: request.id,
            contextID: request.contextID,
            callerNodeID: request.callerNodeID,
            targetNodeID: request.targetNodeID,
            actionID: request.call.action,
            content: [],
            isError: true,
            errorMessage: "cancelled"
        )
    }

    /// Stops a call running on this device, whoever asked for it. If its agent
    /// run was allowed to go on calling the action, it has to ask again.
    @KeepTalkingOperation(.public)
    private static func stopActionRun(_ kt: any KeepTalkingActionContext, _ requestID: UUID) {
        let run = kt.actionRuns.runs.current.first { $0.call.id == requestID }
        if let use = run.flatMap(ActionCallStateCoordinator.AgentRunUse.init) {
            kt.actionCallCoordinator.disallow { $0 == use }
        }
        kt.actionCallCoordinator.stop(requestID: requestID)
    }

    @KeepTalkingOperation
    private static func handleIncomingCancelRequest(
        _ kt: KeepTalkingClient,
        _ request: KeepTalkingActionCallRequest
    ) -> KeepTalkingActionCallResult {
        guard
            let raw = request.call.arguments["target_request_id"]?.stringValue,
            let targetID = UUID(uuidString: raw)
        else {
            return actionCallCancelledResult(request)
        }
        let canceller = request.callerNodeID
        let outcome = kt.actionCallCoordinator.cancelIncoming(
            targetID: targetID,
            canceller: canceller
        )
        kt.onLog?(
            "[action-cancel/recv] target=\(targetID.uuidString.prefix(8)) caller=\(canceller.uuidString.prefix(8)) → \(outcome)"
        )

        return KeepTalkingActionCallResult(
            requestID: request.id,
            contextID: request.contextID,
            callerNodeID: request.callerNodeID,
            targetNodeID: request.targetNodeID,
            actionID: cancelActionID,
            content: [.text(text: "cancel accepted", annotations: nil, _meta: nil)],
            isError: false
        )
    }

    @KeepTalkingOperation
    private static func sendCancelFireAndForget(
        _ kt: KeepTalkingClient,
        requestID: UUID,
        targetNodeID: UUID,
        contextID: UUID,
        reason: KeepTalkingActionCancelReason = .runAborted
    ) {
        let call = KeepTalkingActionCall(
            action: cancelActionID,
            arguments: [
                "target_request_id": .string(requestID.uuidString.lowercased()),
                "reason": .string(reason.rawValue),
            ]
        )
        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: kt.config.node,
            targetNodeID: targetNodeID,
            call: call
        )
        kt.onLog?(
            "[action-cancel/send] target_request=\(requestID.uuidString.prefix(8)) to=\(targetNodeID.uuidString.prefix(8)) reason=\(reason.rawValue)"
        )
        Task {
            try? await sendRemoteActionCallRequest(request, deliveryDescription: "cancel")(kt)
        }
    }
}
