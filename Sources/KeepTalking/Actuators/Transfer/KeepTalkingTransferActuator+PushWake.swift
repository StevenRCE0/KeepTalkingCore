import FluentKit
import Foundation

extension KeepTalkingTransferActuator {
    private static let maxPushWakeRevocationMessageIDs = 48
    private static let maxPushWakePreviewCharacters = 160
    private static let maxContextWakeEnvelopeBytes = 4096 - 256

    @KeepTalkingOperation
    private static func sendContextWakeNotificationsIfNeeded(
        _ kt: KeepTalkingClientContext,
        for context: KeepTalkingContext,
        message: KeepTalkingContextMessage,
        carriesAttachments: Bool
    ) async {
        guard let wakeService = kt.wakeService, let contextID = context.id else { return }
        let handles = await contextWakeHandles(kt, for: context)
        guard
            !handles.isEmpty,
            let envelopes = await contextWakeEnvelopes(
                kt,
                for: message,
                carriesAttachments: carriesAttachments,
                in: contextID
            )
        else {
            return
        }

        for (nodeID, handle) in handles {
            do {
                var outcome = try await wakeService.sendPushWake(
                    .context,
                    handle: handle,
                    payload: envelopes.fitting
                )
                if outcome.status == 413, envelopes.fitting != envelopes.smallest {
                    outcome = try await wakeService.sendPushWake(
                        .context,
                        handle: handle,
                        payload: envelopes.smallest
                    )
                }
                logRefusedWake(kt, outcome, kind: "context", node: nodeID)
            } catch {
                kt.onLog?(
                    "[push-wake][context] failed node=\(nodeID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    private static func contextWakeEnvelopes(
        _ kt: KeepTalkingClientContext,
        for message: KeepTalkingContextMessage,
        carriesAttachments: Bool,
        in contextID: UUID
    ) async -> (
        fitting: KeepTalkingPushWakeContextEnvelope,
        smallest: KeepTalkingPushWakeContextEnvelope
    )? {
        guard let preview = pushWakePreview(for: message) else { return nil }
        let imagePreviews = pushWakeImagePreviews(for: message)

        var tracks: [KeepTalkingPushWakeContextPayload.Track] = []
        if !carriesAttachments {
            tracks.append(.message(message))
        }
        tracks.append(.preview(preview))
        let payloads = tracks.flatMap { track in
            imagePreviews.isEmpty
                ? [KeepTalkingPushWakeContextPayload(track: track)]
                : [
                    KeepTalkingPushWakeContextPayload(track: track, imagePreviews: imagePreviews),
                    KeepTalkingPushWakeContextPayload(track: track),
                ]
        }

        var sealed: [KeepTalkingPushWakeContextEnvelope] = []
        for payload in payloads {
            do {
                sealed.append(
                    try await encryptedContextWakeEnvelope(
                        contextID: contextID,
                        sealing: payload
                    )(kt)
                )
            } catch {
                kt.onLog?(
                    "[push-wake][context] failed to seal context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
                return nil
            }
        }
        guard
            let smallest = sealed.last,
            let fitting = sealed.first(where: {
                ((try? JSONEncoder().encode($0).count) ?? .max) <= maxContextWakeEnvelopeBytes
            })
        else {
            return nil
        }
        return (fitting, smallest)
    }

    private static func pushWakePreview(
        for message: KeepTalkingContextMessage
    ) -> KeepTalkingPushWakeMessagePreview? {
        let rawContent = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawContent.isEmpty else { return nil }
        let previewText = String(rawContent.prefix(maxPushWakePreviewCharacters))
        return KeepTalkingPushWakeMessagePreview(
            sender: message.sender,
            content: previewText,
            isTruncated: rawContent.count > previewText.count,
            messageID: message.id
        )
    }

    private static func pushWakeImagePreviews(
        for message: KeepTalkingContextMessage
    ) -> [KeepTalkingPushWakeImagePreview] {
        []
    }

    @KeepTalkingOperation
    private static func sendContextWakeRevocationsIfNeeded(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID,
        messageIDs: [UUID]
    ) async {
        guard
            let wakeService = kt.wakeService,
            !messageIDs.isEmpty,
            let context = try? await KeepTalkingContext.find(
                contextID,
                on: kt.localStore.database
            )
        else {
            return
        }
        let handles = await contextWakeHandles(kt, for: context)
        guard !handles.isEmpty else { return }

        for start in stride(from: 0, to: messageIDs.count, by: maxPushWakeRevocationMessageIDs) {
            let batch = Array(
                messageIDs[
                    start..<min(
                        start + maxPushWakeRevocationMessageIDs,
                        messageIDs.count
                    )
                ]
            )
            guard
                let envelope = try? await encryptedContextWakeEnvelope(
                    contextID: contextID,
                    sealing: KeepTalkingPushWakeRevocation(messageIDs: batch)
                )(kt)
            else {
                kt.onLog?(
                    "[push-wake][revoke] failed to seal context=\(contextID.uuidString.lowercased()) batch=\(start / maxPushWakeRevocationMessageIDs)"
                )
                continue
            }
            for (nodeID, handle) in handles {
                do {
                    let outcome = try await wakeService.sendPushWake(
                        .revocation,
                        handle: handle,
                        payload: envelope
                    )
                    logRefusedWake(kt, outcome, kind: "revoke", node: nodeID)
                } catch {
                    kt.onLog?(
                        "[push-wake][revoke] failed node=\(nodeID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )
                }
            }
        }
    }

    private static func contextWakeHandles(
        _ kt: KeepTalkingClientContext,
        for context: KeepTalkingContext
    ) async -> [(nodeID: UUID, handle: KeepTalkingPushWakeHandle)] {
        let relations =
            (try? await KeepTalkingNodeRelation.query(on: kt.localStore.database)
                .filter(\.$from.$id, .equal, kt.config.node)
                .all()) ?? []

        var targets: [(nodeID: UUID, handle: KeepTalkingPushWakeHandle)] = []
        for relation in relations where relation.relationship.allows(context: context) {
            let nodeID = relation.$to.id
            guard nodeID != kt.config.node else { continue }
            guard
                let remoteNode = try? await KeepTalkingNode.query(on: kt.localStore.database)
                    .filter(\.$id, .equal, nodeID)
                    .first(),
                let handles = remoteNode.contextWakeHandles
            else {
                continue
            }
            targets +=
                handles
                .filter { $0.purpose == .contextMessage && $0.contextID == context.id }
                .map { (nodeID, $0) }
        }
        return targets
    }

    @KeepTalkingOperation
    private static func sendActionWakeIfNeeded(
        _ kt: KeepTalkingClientContext,
        actionOwner: UUID,
        call: KeepTalkingActionCall,
        context: KeepTalkingContext
    ) async {
        guard let wakeService = kt.wakeService else { return }

        guard
            let action = try? await KeepTalkingAction.query(on: kt.localStore.database)
                .filter(\.$id, .equal, call.action)
                .first(),
            action.blockingAuthorisation == true
        else {
            return
        }

        let relation = try? await KeepTalkingNodeRelation.query(on: kt.localStore.database)
            .filter(\.$from.$id, .equal, actionOwner)
            .filter(\.$to.$id, .equal, kt.config.node)
            .first()
        guard let relationID = relation?.id else { return }

        guard
            let relationAction =
                try? await KeepTalkingNodeRelationActionRelation
                .query(on: kt.localStore.database)
                .filter(\.$relation.$id, .equal, relationID)
                .filter(\.$action.$id, .equal, call.action)
                .first(),
            let wakeHandles = relationAction.wakeHandles,
            !wakeHandles.isEmpty
        else {
            return
        }

        let payload = KeepTalkingPushWakeActionPayload(
            contextID: (try? context.requireID()) ?? context.id ?? UUID(),
            senderNodeID: kt.config.node,
            actionID: call.action
        )
        guard
            let envelope = try? await encryptPushWakeActionPayload(
                payload,
                recipientNodeID: actionOwner
            )(kt)
        else {
            return
        }

        for handle in wakeHandles {
            do {
                let outcome = try await wakeService.sendPushWake(
                    .action,
                    handle: handle,
                    payload: envelope
                )
                logRefusedWake(kt, outcome, kind: "action", node: actionOwner)
            } catch {
                kt.onLog?(
                    "[push-wake][action] failed node=\(actionOwner.uuidString.lowercased()) action=\(call.action.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    @KeepTalkingOperation
    private static func encryptedContextWakeEnvelope(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        sealing payload: some Encodable & Sendable
    ) async throws -> KeepTalkingPushWakeContextEnvelope {
        let secret = try await KeepTalkingNodesActuator.ensureGroupChatSecret(for: contextID)(kt)
        let encoded = try JSONEncoder().encode(payload)
        let ciphertext = try KeepTalkingPreviewCrypto.encryptString(
            String(decoding: encoded, as: UTF8.self),
            secret: secret
        )

        return KeepTalkingPushWakeContextEnvelope(ciphertext: ciphertext)
    }

    private static func logRefusedWake(
        _ kt: KeepTalkingClientContext,
        _ outcome: KeepTalkingPushWakeOutcome,
        kind: String,
        node: UUID
    ) {
        guard !outcome.isAccepted else { return }
        kt.onLog?(
            "[push-wake][\(kind)] refused node=\(node.uuidString.lowercased()) status=\(outcome.status) reason=\(outcome.reason)"
        )
    }

    @KeepTalkingOperation
    private static func encryptPushWakeActionPayload(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingPushWakeActionPayload,
        recipientNodeID: UUID
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(payload)
        return try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
            encoded,
            recipientNodeID: recipientNodeID,
            purpose: "push-wake-action"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func decryptPushWakeActionPayload(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingPushWakeActionPayload {
        try await decryptPushWakeActionPayload(
            envelope,
            localNodeID: kt.config.node,
            remoteNodeID: envelope.senderNodeID,
            keychain: kt.keychain
        )(kt.database)
    }

    @KeepTalkingOperation(.public)
    private static func decryptPushWakeActionPayload(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        remoteNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> KeepTalkingPushWakeActionPayload {
        let payload = try await KeepTalkingCryptoActuator.decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: remoteNodeID,
            localNodeID: localNodeID,
            remoteNodeID: remoteNodeID,
            keychain: keychain,
            purpose: "push-wake-action"
        )(database)
        return try JSONDecoder().decode(KeepTalkingPushWakeActionPayload.self, from: payload)
    }
}
