//
//  RegisterMessagingHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerMessagingHandlers(for client: KeepTalkingClient) {
        onMessage { (kt: KeepTalkingClientContext, message: KeepTalkingContextMessage) async throws -> Bool in
            let applied = try await KeepTalkingMessagingActuator.handleIncomingMessage(message)(kt)
            kt.client.debug("Message cast to envelope")
            return applied
        }
        onAttachment {
            (kt: KeepTalkingClientContext, attachment: KeepTalkingContextAttachmentDTO) async throws -> Bool in
            return try await KeepTalkingMessagingActuator.handleIncomingAttachment(attachment)(kt)
        }
    }
}
