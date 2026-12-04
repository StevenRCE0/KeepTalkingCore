//
//  ActionCatalogHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerActionCatalogHandlers(for client: KeepTalkingClient) {
        onActionCatalogRequest { kt, request in
            KeepTalkingActionsActuator.enqueueIncomingActionCatalogRequest(request)(kt)
        }
        onActionCatalogResult { kt, result in
            _ = KeepTalkingActionsActuator.resolvePendingActionCatalogResult(result)(kt)
        }
        onEncryptedActionCatalogRequest { kt, encryptedRequest in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCatalogRequestEnvelope(encryptedRequest)
            )(kt)
            guard let request = decrypted.actionCatalogRequest else {
                return
            }
            KeepTalkingActionsActuator.enqueueIncomingActionCatalogRequest(request)(kt)
        }
        onEncryptedActionCatalogResult { kt, encryptedResult in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCatalogResultEnvelope(encryptedResult)
            )(kt)
            guard let result = decrypted.actionCatalogResult else {
                return
            }
            _ = KeepTalkingActionsActuator.resolvePendingActionCatalogResult(result)(kt)
        }
    }
}
