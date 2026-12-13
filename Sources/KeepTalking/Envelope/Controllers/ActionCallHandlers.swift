//
//  ActionCallHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerActionCallHandlers(for client: KeepTalkingClient) {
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
