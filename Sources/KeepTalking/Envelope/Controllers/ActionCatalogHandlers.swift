//
//  ActionCatalogHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerActionCatalogHandlers(for client: KeepTalkingClient) {
        onActionCatalogRequest { [weak client] request in
            client?.enqueueIncomingActionCatalogRequest(request)
        }
        onActionCatalogResult { [weak client] result in
            _ = client?.resolvePendingActionCatalogResult(result)
        }
        onEncryptedActionCatalogRequest { [weak client] encryptedRequest in
            guard let client else { return }
            let decrypted = try await client.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCatalogRequestEnvelope(encryptedRequest)
            )
            guard let request = decrypted.actionCatalogRequest else {
                return
            }
            client.enqueueIncomingActionCatalogRequest(request)
        }
        onEncryptedActionCatalogResult { [weak client] encryptedResult in
            guard let client else { return }
            let decrypted = try await client.decryptTrustedEnvelope(
                KeepTalkingEncryptedActionCatalogResultEnvelope(encryptedResult)
            )
            guard let result = decrypted.actionCatalogResult else {
                return
            }
            _ = client.resolvePendingActionCatalogResult(result)
        }
    }
}
