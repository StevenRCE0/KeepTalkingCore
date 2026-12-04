//
//  NodeHandlers.swift
//  KeepTalking
//
//  Created by 砚渤 on 29/03/2026.
//

import Foundation

extension KeepTalkingEnvelopeAsyncHandlers {
    mutating func registerNodeHandlers(for client: KeepTalkingClient) {
        onNode { kt, node in
            try await KeepTalkingNodesActuator.mergeDiscoveredNode(node)(kt)
        }
        onNodeStatus { kt, status in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status)(kt)
        }
        onEncryptedNodeStatus { kt, payload in
            guard payload.recipientNodeID == kt.config.node else {
                return
            }
            let status = try await KeepTalkingNodesActuator.decryptNodeStatusEnvelope(payload)(kt)
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                status,
                sealed: true
            )(kt)
        }
        onP2PPresence { kt, presence in
            guard presence.node != kt.config.node else {
                return
            }
            try await KeepTalkingNodesActuator.handleIncomingP2PPresence(presence)(kt)
        }
    }
}
