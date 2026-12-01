//
//  RegisterMessagingHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerMessagingHandlers(for client: KeepTalkingClient) {
        onMessage { [weak client] (message: KeepTalkingContextMessage) async throws -> Bool in
            guard let client else { return false }
            let applied = try await client.handleIncomingMessage(message)
            client.debug("Message cast to envelope")
            return applied
        }
        onAttachment {
            [weak client]
            (attachment: KeepTalkingContextAttachmentDTO) async throws -> Bool in
            guard let client else { return false }
            return try await client.handleIncomingAttachment(attachment)
        }
    }
}
