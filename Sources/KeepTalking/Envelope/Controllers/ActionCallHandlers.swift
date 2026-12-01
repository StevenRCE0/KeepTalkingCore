//
//  ActionCallHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerActionCallHandlers(for client: KeepTalkingClient) {
        onActionCallRequest { [weak client] request in
            guard let client else { return }
            client.prefetchOneTimeBlobs(for: request)
            client.enqueueIncomingActionCallRequest(request)
        }
        onRequestAck { [weak client] acknowledgement in
            guard let client, acknowledgement.callerNodeID == client.config.node else {
                return
            }
            client.handleIncomingRequestAck(acknowledgement)
        }
        onActionCallResult { [weak client] result in
            guard let client else { return }
            client.prefetchOneTimeBlobs(for: result)
            _ = client.resolvePendingActionCall(result)
        }
        onEncryptedActionCallRequest { [weak client] encryptedRequest in
            guard let client else { return }
            let decrypted = try await client.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCallRequestEnvelope(encryptedRequest)
            )
            guard let request = decrypted.actionCallRequest else {
                return
            }
            client.prefetchOneTimeBlobs(for: request)
            client.enqueueIncomingActionCallRequest(request)
        }
        onEncryptedRequestAck { [weak client] encryptedAcknowledgement in
            guard let client else { return }
            let decrypted = try await client.decryptTrustedEnvelope(
                KeepTalkingEncryptedRequestAckEnvelope(encryptedAcknowledgement)
            )
            guard
                let acknowledgement = decrypted.requestAck,
                acknowledgement.callerNodeID == client.config.node
            else {
                return
            }
            client.handleIncomingRequestAck(acknowledgement)
        }
        onEncryptedActionCallResult { [weak client] encryptedResult in
            guard let client else { return }
            let decrypted = try await client.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCallResultEnvelope(encryptedResult)
            )
            guard let result = decrypted.actionCallResult else {
                return
            }
            client.prefetchOneTimeBlobs(for: result)
            _ = client.resolvePendingActionCall(result)
        }
        onEncryptedAgentTurnContinuationResponse { [weak client] encryptedResponse in
            guard let client else { return }
            let decrypted = try await client.decryptTrustedEnvelope(
                KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope(encryptedResponse)
            )
            guard let response = decrypted.agentTurnContinuationResponse else {
                return
            }
            await client.handleIncomingAgentTurnContinuationResponse(response)
        }
    }
}
