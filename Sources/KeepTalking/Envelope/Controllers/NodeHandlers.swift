//
//  NodeHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerNodeHandlers(for client: KeepTalkingClient) {
        onNode { [weak client] node in
            try await client?.mergeDiscoveredNode(node)
        }
        onNodeStatus { [weak client] status in
            try await client?.mergeDiscoveredNodeStatus(status)
        }
        onEncryptedNodeStatus { [weak client] payload in
            guard let client, payload.recipientNodeID == client.config.node else {
                return
            }
            let status = try await client.decryptNodeStatusEnvelope(payload)
            try await client.mergeDiscoveredNodeStatus(status, sealed: true)
        }
        onP2PPresence { [weak client] presence in
            guard let client, presence.node != client.config.node else {
                return
            }
            try await client.handleIncomingP2PPresence(presence)
        }
    }
}
