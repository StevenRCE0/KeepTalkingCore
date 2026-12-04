//
//  ActionCallHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerActionCallHandlers(for client: KeepTalkingClient) {
        onActionCallRequest { kt, request in
            KeepTalkingTransferActuator.prefetchOneTimeBlobs(for: request)(kt)
            KeepTalkingActionsActuator.enqueueIncomingActionCallRequest(request)(kt)
        }
        onRequestAck { kt, acknowledgement in
            guard acknowledgement.callerNodeID == kt.config.node else {
                return
            }
            KeepTalkingActionsActuator.handleIncomingRequestAck(acknowledgement)(kt)
        }
        onActionCallResult { kt, result in
            KeepTalkingTransferActuator.prefetchOneTimeBlobs(for: result)(kt)
            _ = KeepTalkingActionsActuator.resolvePendingActionCall(result)(kt)
        }
        onEncryptedActionCallRequest { kt, encryptedRequest in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCallRequestEnvelope(encryptedRequest)
            )(kt)
            guard let request = decrypted.actionCallRequest else {
                return
            }
            KeepTalkingTransferActuator.prefetchOneTimeBlobs(for: request)(kt)
            KeepTalkingActionsActuator.enqueueIncomingActionCallRequest(request)(kt)
        }
        onEncryptedRequestAck { kt, encryptedAcknowledgement in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(
                KeepTalkingEncryptedRequestAckEnvelope(encryptedAcknowledgement)
            )(kt)
            guard
                let acknowledgement = decrypted.requestAck,
                acknowledgement.callerNodeID == kt.config.node
            else {
                return
            }
            KeepTalkingActionsActuator.handleIncomingRequestAck(acknowledgement)(kt)
        }
        onEncryptedActionCallResult { kt, encryptedResult in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCallResultEnvelope(encryptedResult)
            )(kt)
            guard let result = decrypted.actionCallResult else {
                return
            }
            KeepTalkingTransferActuator.prefetchOneTimeBlobs(for: result)(kt)
            _ = KeepTalkingActionsActuator.resolvePendingActionCall(result)(kt)
        }
        onEncryptedAgentTurnContinuationResponse { kt, encryptedResponse in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(
                KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope(encryptedResponse)
            )(kt)
            guard let response = decrypted.agentTurnContinuationResponse else {
                return
            }
            await KeepTalkingOrchestrationActuator.handleIncomingAgentTurnContinuationResponse(response)(kt)
        }
    }
}
