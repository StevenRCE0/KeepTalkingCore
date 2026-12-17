import Foundation
import MCP

/// Canonical presentation order for tool-call parameters.
extension KeepTalkingActionsActuator {
    private static let priorityKeys = [
        "command", "exit_code", "stdout", "stderr", "summary", "result",
    ]

    public static func ordered(
        _ parameters: [String: String]
    ) -> [(key: String, value: String)] {
        let priorityIndex = Dictionary(
            uniqueKeysWithValues: priorityKeys.enumerated().map { ($1, $0) }
        )
        return parameters.sorted { lhs, rhs in
            switch (priorityIndex[lhs.key], priorityIndex[rhs.key]) {
                case (let l?, let r?): return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                default: return lhs.key < rhs.key
            }
        }
        .map { (key: $0.key, value: $0.value) }
    }

    public static func displayStrings(
        from arguments: [String: Value]
    ) -> [String: String] {
        arguments.reduce(into: [:]) { result, entry in
            result[entry.key] = entry.value.stringValue ?? entry.value.description
        }
    }

    static func clipped(_ parameters: [String: String]) -> [String: String] {
        parameters.mapValues {
            $0.clipped(
                toUTF8Bytes: ToolOutputBudget.contextBytes,
                hint: "The full output went to the agent only."
            )
        }
    }
}

extension KeepTalkingActionsActuator {
    static let sealedParametersPurpose = "call-parameters"

    @KeepTalkingOperation
    private static func sealCallParameters(
        _ kt: KeepTalkingClient,
        _ parameters: [String: String],
        for peerNodeID: UUID?
    ) async -> Data? {
        guard !parameters.isEmpty else { return nil }
        do {
            let encoded = try JSONEncoder().encode(clipped(parameters))
            let envelope = try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
                encoded,
                recipientNodeID: peerNodeID ?? kt.config.node,
                purpose: sealedParametersPurpose
            )(kt)

            return try JSONEncoder().encode(envelope)
        } catch {
            kt.onLog?(
                "[sealed-params] seal failed peer=\(peerNodeID?.uuidString.lowercased() ?? "self"): \(error.localizedDescription)"
            )

            return nil
        }
    }

    @KeepTalkingOperation(.public)
    private static func openSealedCallParameters(
        _ kt: any KeepTalkingReceivingContext,
        _ sealed: Data
    ) async -> [String: String]? {
        guard
            let envelope = try? JSONDecoder().decode(
                KeepTalkingAsymmetricCipherEnvelope.self,
                from: sealed
            ),
            let payload = await openAsymmetricPayloadFromEitherEnd(
                kt,
                envelope,
                purpose: sealedParametersPurpose
            )
        else {
            return nil
        }

        return try? JSONDecoder().decode([String: String].self, from: payload)
    }

    @KeepTalkingOperation(.public)
    private static func continuationCallParameters(
        _ kt: any KeepTalkingReceivingContext,
        for message: KeepTalkingContextMessage
    ) async -> [String: String]? {
        guard
            case .agentTurnContinuation(
                let toolCallID, _, let targetNodeID, _, let encryptedPayload, _
            ) = message.type,
            let originNodeID = message.sender.nodeID
        else {
            return nil
        }
        if let requestID = UUID(uuidString: toolCallID),
            let live = kt.actionCallCoordinator.approval(requestID: requestID)?.parameters
        {
            return live.isEmpty ? nil : live
        }

        let envelope = KeepTalkingAsymmetricCipherEnvelope(
            senderNodeID: originNodeID,
            recipientNodeID: targetNodeID,
            ciphertext: encryptedPayload
        )
        guard
            let payload = await openAsymmetricPayloadFromEitherEnd(
                kt,
                envelope,
                purpose: "action-call-request"
            ),
            let request = try? JSONDecoder().decode(
                KeepTalkingActionCallRequest.self,
                from: payload
            )
        else {
            return nil
        }

        let parameters = KeepTalkingActionsActuator.displayStrings(
            from: request.call.arguments
        )

        return parameters.isEmpty ? nil : parameters
    }

    private static func openAsymmetricPayloadFromEitherEnd(
        _ kt: any KeepTalkingReceivingContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        purpose: String
    ) async -> Data? {
        if envelope.recipientNodeID == kt.config.node,
            let payload = try? await KeepTalkingCryptoActuator.decryptAsymmetricPayload(
                envelope,
                expectedSenderNodeID: envelope.senderNodeID,
                purpose: purpose
            )(kt)
        {
            return payload
        }
        if envelope.senderNodeID == kt.config.node,
            let payload = try? await KeepTalkingCryptoActuator.decryptAsymmetricPayloadAsSender(
                envelope,
                purpose: purpose
            )(kt)
        {
            return payload
        }
        return nil
    }
}
