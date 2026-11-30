import FluentKit
import Foundation

extension KeepTalkingClient {
    /// Ids per revocation push; 48 seal to roughly 2.8 KB of payload, well
    /// under APNs' 4 KB cap.
    private static let maxPushWakeRevocationMessageIDs = 48
    private static let maxPushWakePreviewCharacters = 160
    /// The SFU refuses an APNs body over 4096 bytes; this much of it is its
    /// own `aps` placeholder, the handle id and the keys around the envelope.
    private static let maxContextWakeEnvelopeBytes = 4096 - 256

    func sendContextWakeNotificationsIfNeeded(
        for context: KeepTalkingContext,
        message: KeepTalkingContextMessage,
        carriesAttachments: Bool
    ) async {
        guard let wakeService, let contextID = context.id else { return }
        let handles = await contextWakeHandles(for: context)
        guard
            !handles.isEmpty,
            let envelopes = await contextWakeEnvelopes(
                for: message,
                carriesAttachments: carriesAttachments,
                in: contextID
            )
        else {
            return
        }

        for (nodeID, handle) in handles {
            do {
                var outcome = try await wakeService.sendPushWake(.context, handle: handle, payload: envelopes.fitting)
                if outcome.status == 413, envelopes.fitting != envelopes.smallest {
                    outcome = try await wakeService.sendPushWake(.context, handle: handle, payload: envelopes.smallest)
                }
                logRefusedWake(outcome, kind: "context", node: nodeID)
            } catch {
                onLog?(
                    "[push-wake][context] failed node=\(nodeID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    /// The first sealed payload that fits, richest first, and the plain
    /// preview to fall back on should the SFU still find it too large.
    private func contextWakeEnvelopes(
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
                sealed.append(try await encryptedContextWakeEnvelope(contextID: contextID, sealing: payload))
            } catch {
                onLog?(
                    "[push-wake][context] failed to seal context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
                return nil
            }
        }
        guard
            let smallest = sealed.last,
            let fitting = sealed.first(where: {
                ((try? JSONEncoder().encode($0).count) ?? .max) <= Self.maxContextWakeEnvelopeBytes
            })
        else {
            return nil
        }
        return (fitting, smallest)
    }

    private func pushWakePreview(
        for message: KeepTalkingContextMessage
    ) -> KeepTalkingPushWakeMessagePreview? {
        let rawContent = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawContent.isEmpty else { return nil }
        let previewText = String(rawContent.prefix(Self.maxPushWakePreviewCharacters))
        return KeepTalkingPushWakeMessagePreview(
            sender: message.sender,
            content: previewText,
            isTruncated: rawContent.count > previewText.count,
            messageID: message.id
        )
    }

    private func pushWakeImagePreviews(
        for message: KeepTalkingContextMessage
    ) -> [KeepTalkingPushWakeImagePreview] {
        []
    }

    /// Takes back, on peers' devices, the notifications `messageIDs` raised.
    ///
    /// Only the deleting node sends it — nodes merging the tombstones don't —
    /// and it goes to every context wake handle, since this node can't know
    /// which devices a message's sender woke. The push is silent; the app
    /// removes whichever delivered notification names one of the ids. Best
    /// effort: a device that misses it clears the notification once the
    /// tombstones sync in.
    func sendContextWakeRevocationsIfNeeded(
        in contextID: UUID,
        messageIDs: [UUID]
    ) async {
        guard
            let wakeService,
            !messageIDs.isEmpty,
            let context = try? await KeepTalkingContext.find(
                contextID,
                on: localStore.database
            )
        else {
            return
        }
        let handles = await contextWakeHandles(for: context)
        guard !handles.isEmpty else { return }

        for start in stride(
            from: 0,
            to: messageIDs.count,
            by: Self.maxPushWakeRevocationMessageIDs
        ) {
            let batch = Array(
                messageIDs[
                    start..<min(
                        start + Self.maxPushWakeRevocationMessageIDs,
                        messageIDs.count
                    )
                ]
            )
            guard
                let envelope = try? await encryptedContextWakeEnvelope(
                    contextID: contextID,
                    sealing: KeepTalkingPushWakeRevocation(messageIDs: batch)
                )
            else {
                // One batch failing to seal is no reason to drop the rest.
                onLog?(
                    "[push-wake][revoke] failed to seal context=\(contextID.uuidString.lowercased()) batch=\(start / Self.maxPushWakeRevocationMessageIDs)"
                )
                continue
            }
            for (nodeID, handle) in handles {
                do {
                    let outcome = try await wakeService.sendPushWake(.revocation, handle: handle, payload: envelope)
                    logRefusedWake(outcome, kind: "revoke", node: nodeID)
                } catch {
                    onLog?(
                        "[push-wake][revoke] failed node=\(nodeID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )
                }
            }
        }
    }

    /// Every other node's wake handle for `context`, over relations that
    /// admit it.
    private func contextWakeHandles(
        for context: KeepTalkingContext
    ) async -> [(nodeID: UUID, handle: KeepTalkingPushWakeHandle)] {
        let relations =
            (try? await KeepTalkingNodeRelation.query(
                on: localStore.database
            )
            .filter(\.$from.$id, .equal, config.node)
            .all()) ?? []

        var targets: [(nodeID: UUID, handle: KeepTalkingPushWakeHandle)] = []
        for relation in relations where relation.relationship.allows(context: context) {
            let nodeID = relation.$to.id
            guard nodeID != config.node else {
                continue
            }
            guard
                let remoteNode = try? await KeepTalkingNode.query(
                    on: localStore.database
                )
                .filter(\.$id, .equal, nodeID)
                .first(),
                let handles = remoteNode.contextWakeHandles
            else {
                continue
            }
            targets +=
                handles
                .filter {
                    $0.purpose == .contextMessage
                        && $0.contextID == context.id
                }
                .map { (nodeID, $0) }
        }
        return targets
    }

    func sendActionWakeIfNeeded(
        actionOwner: UUID,
        call: KeepTalkingActionCall,
        context: KeepTalkingContext
    ) async {
        guard let wakeService else { return }

        //        guard !isNodeOnline(actionOwner) else {
        //            return
        //        }

        guard
            let action = try? await KeepTalkingAction.query(on: localStore.database)
                .filter(\.$id, .equal, call.action)
                .first(),
            action.blockingAuthorisation == true
        else {
            return
        }

        let relation = try? await KeepTalkingNodeRelation.query(
            on: localStore.database
        )
        .filter(\.$from.$id, .equal, actionOwner)
        .filter(\.$to.$id, .equal, config.node)
        .first()
        guard let relationID = relation?.id else {
            return
        }

        guard
            let relationAction =
                try? await KeepTalkingNodeRelationActionRelation
                .query(on: localStore.database)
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
            senderNodeID: config.node,
            actionID: call.action
        )
        guard
            let envelope = try? await encryptPushWakeActionPayload(
                payload,
                recipientNodeID: actionOwner
            )
        else {
            return
        }

        for handle in wakeHandles {
            do {
                let outcome = try await wakeService.sendPushWake(.action, handle: handle, payload: envelope)
                logRefusedWake(outcome, kind: "action", node: actionOwner)
            } catch {
                onLog?(
                    "[push-wake][action] failed node=\(actionOwner.uuidString.lowercased()) action=\(call.action.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    func encryptedContextWakeEnvelope(
        contextID: UUID,
        sealing payload: some Encodable
    ) async throws -> KeepTalkingPushWakeContextEnvelope {
        let secret = try await ensureGroupChatSecret(for: contextID)
        let encoded = try JSONEncoder().encode(payload)
        let ciphertext = try KeepTalkingPreviewCrypto.encryptString(
            String(decoding: encoded, as: UTF8.self),
            secret: secret
        )
        return KeepTalkingPushWakeContextEnvelope(ciphertext: ciphertext)
    }

    private func logRefusedWake(_ outcome: KeepTalkingPushWakeOutcome, kind: String, node: UUID) {
        guard !outcome.isAccepted else { return }
        onLog?(
            "[push-wake][\(kind)] refused node=\(node.uuidString.lowercased()) status=\(outcome.status) reason=\(outcome.reason)"
        )
    }

    func encryptPushWakeActionPayload(
        _ payload: KeepTalkingPushWakeActionPayload,
        recipientNodeID: UUID
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(payload)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: recipientNodeID,
            purpose: "push-wake-action"
        )
    }

    public func decryptPushWakeActionPayload(
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingPushWakeActionPayload {
        try await Self.decryptPushWakeActionPayload(
            envelope,
            localNodeID: config.node,
            remoteNodeID: envelope.senderNodeID,
            on: localStore.database,
            keychain: keychain
        )
    }

    public static func decryptPushWakeActionPayload(
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        remoteNodeID: UUID,
        on database: any Database,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> KeepTalkingPushWakeActionPayload {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: remoteNodeID,
            localNodeID: localNodeID,
            remoteNodeID: remoteNodeID,
            on: database,
            keychain: keychain,
            purpose: "push-wake-action"
        )
        return try JSONDecoder().decode(
            KeepTalkingPushWakeActionPayload.self,
            from: payload
        )
    }
}
