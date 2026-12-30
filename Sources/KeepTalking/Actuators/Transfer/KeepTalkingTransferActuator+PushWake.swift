import FluentKit
import Foundation

extension KeepTalkingTransferActuator {
    private static let maxPushWakeRevocationMessageIDs = 48
    private static let maxPushWakePreviewCharacters = 160
    private static let maxContextWakeEnvelopeBytes = 4096 - 256

    @KeepTalkingOperation
    private static func sendContextWakeNotificationsIfNeeded(
        _ kt: KeepTalkingClient,
        for context: KeepTalkingContext,
        message: KeepTalkingContextMessage,
        carriesAttachments: Bool
    ) async {
        guard let wakeService = kt.wakeService, let contextID = context.id else { return }
        let handles = await contextWakeHandles(kt, for: context, forMessageFrom: message.sender)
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
        _ kt: KeepTalkingClient,
        for message: KeepTalkingContextMessage,
        carriesAttachments: Bool,
        in contextID: UUID
    ) async -> (
        fitting: KeepTalkingPushWakeContextEnvelope,
        smallest: KeepTalkingPushWakeContextEnvelope
    )? {
        guard let preview = pushWakePreview(for: message) else { return nil }
        var tracks: [KeepTalkingPushWakeContextPayload.Track] = []
        if !carriesAttachments {
            tracks.append(.message(message))
        }
        tracks.append(.preview(preview))

        var sealed: [KeepTalkingPushWakeContextEnvelope] = []
        for track in tracks {
            do {
                sealed.append(
                    try await encryptedContextWakeEnvelope(
                        contextID: contextID,
                        sealing: KeepTalkingPushWakeContextPayload(track: track)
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

    @KeepTalkingOperation
    private static func sendContextWakeRevocationsIfNeeded(
        _ kt: KeepTalkingClient,
        in contextID: UUID,
        messageIDs: [UUID]
    ) async {
        guard
            let wakeService = kt.wakeService,
            !messageIDs.isEmpty,
            let context = try? await KeepTalkingContext.find(
                contextID,
                on: kt.database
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
        _ kt: KeepTalkingClient,
        for context: KeepTalkingContext,
        forMessageFrom sender: KeepTalkingContextMessage.Sender? = nil
    ) async -> [(nodeID: UUID, handle: KeepTalkingPushWakeHandle)] {
        let relations =
            (try? await KeepTalkingNodeRelation.query(on: kt.database)
                .filter(\.$from.$id, .equal, kt.config.node)
                .all()) ?? []

        var targets: [(nodeID: UUID, handle: KeepTalkingPushWakeHandle)] = []
        for relation in relations where relation.relationship.isTrustedOrOwner {
            let nodeID = relation.$to.id
            guard nodeID != kt.config.node else { continue }
            if relation.relationship == .owner, let sender {
                let ownDevices =
                    (try? await KeepTalkingPreferences.find(nodeID, on: kt.database))?.notifications?.ownDevices
                    ?? KeepTalkingOwnDeviceNotifications()
                guard ownDevices.receives(sender) else { continue }
            }
            guard
                let remoteNode = try? await KeepTalkingNode.query(on: kt.database)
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
    private static func wakeHost(
        _ kt: KeepTalkingClient,
        _ hostNodeID: UUID,
        for card: KeepTalkingContextMessage,
        actionID: UUID
    ) async {
        guard let wakeService = kt.wakeService, let cardID = card.id else { return }
        let handles = await actionWakeHandles(kt, host: hostNodeID, actionID: actionID)
        guard !handles.isEmpty else { return }

        let whole = KeepTalkingPushWakeActionPayload(
            contextID: card.$context.id,
            senderNodeID: kt.config.node,
            actionID: actionID,
            cardID: cardID,
            card: card
        )
        var reference = whole
        reference.card = nil
        do {
            let sealed = try await encryptPushWakeActionPayload(whole, recipientNodeID: hostNodeID)(kt)
            let smallest = try await encryptPushWakeActionPayload(reference, recipientNodeID: hostNodeID)(kt)
            let fits = try JSONEncoder().encode(sealed).count <= maxContextWakeEnvelopeBytes
            for handle in handles {
                var outcome = try await wakeService.sendPushWake(
                    .action,
                    handle: handle,
                    payload: fits ? sealed : smallest
                )
                if outcome.status == 413, fits {
                    outcome = try await wakeService.sendPushWake(.action, handle: handle, payload: smallest)
                }
                logRefusedWake(kt, outcome, kind: "action", node: hostNodeID)
            }
        } catch {
            kt.onLog?(
                "[push-wake][action] failed node=\(hostNodeID.uuidString.lowercased()) action=\(actionID.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
    }

    private static func actionWakeHandles(
        _ kt: KeepTalkingClient,
        host: UUID,
        actionID: UUID
    ) async -> [KeepTalkingPushWakeHandle] {
        let relations = try? await KeepTalkingNodeRelation.query(on: kt.database)
            .filter(\.$from.$id, .equal, host)
            .filter(\.$to.$id, .equal, kt.config.node)
            .all()
        let relationIDs = (relations ?? []).compactMap(\.id)
        guard !relationIDs.isEmpty else { return [] }
        let grants = try? await KeepTalkingNodeRelationActionRelation.query(on: kt.database)
            .filter(\.$relation.$id ~~ relationIDs)
            .filter(\.$action.$id, .equal, actionID)
            .all()

        return (grants ?? []).first { $0.wakeHandles?.isEmpty == false }?.wakeHandles ?? []
    }

    @KeepTalkingOperation
    private static func encryptedContextWakeEnvelope(
        _ kt: KeepTalkingClient,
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
        _ kt: KeepTalkingClient,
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
        _ kt: KeepTalkingClient,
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
    private static func receiveActionWake(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> KeepTalkingPushWakeActionPayload {
        let wake = try await openSealedPush(
            database,
            KeepTalkingPushWakeActionPayload.self,
            envelope,
            purpose: "push-wake-action",
            localNodeID: localNodeID,
            keychain: keychain
        )
        guard wake.senderNodeID == envelope.senderNodeID else { throw KeepTalkingClientError.notAuthorized }
        if let card = wake.card, try await isGenuine(card, in: wake, localNodeID: localNodeID, on: database) {
            _ = try await KeepTalkingMessagingActuator.storeIncomingMessages(
                [card],
                in: wake.contextID,
                localNodeID: localNodeID
            )(database)
        }

        return wake
    }

    private static func isGenuine(
        _ card: KeepTalkingContextMessage,
        in wake: KeepTalkingPushWakeActionPayload,
        localNodeID: UUID,
        on database: any Database
    ) async throws -> Bool {
        guard
            card.id == wake.cardID,
            card.$context.id == wake.contextID,
            card.sender.nodeID == wake.senderNodeID,
            case .agentTurnContinuation(_, wake.actionID, localNodeID, _, _, .pending) = card.type,
            let action = try await KeepTalkingAction.find(wake.actionID, on: database),
            let caller = try await KeepTalkingNode.find(wake.senderNodeID, on: database),
            let context = try await KeepTalkingContext.find(wake.contextID, on: database),
            let scope = try await KeepTalkingActionsActuator.allowedActionScope(
                node: caller,
                action: action,
                context: context
            )(database)
        else { return false }

        return !scope.isDenied
    }

    @KeepTalkingOperation(.public)
    private static func decryptPushWakeApprovalAsk(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> KeepTalkingApprovalAsk {
        let ask = try await openSealedPush(
            database,
            KeepTalkingApprovalAsk.self,
            envelope,
            purpose: "push-wake-approval",
            localNodeID: localNodeID,
            keychain: keychain
        )
        guard ask.hostNodeID == envelope.senderNodeID else { throw KeepTalkingClientError.notAuthorized }

        return ask
    }

    @KeepTalkingOperation(.public)
    private static func decryptPushWakeApprovalSettlement(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> KeepTalkingApprovalSettlement {
        let settlement = try await openSealedPush(
            database,
            KeepTalkingApprovalSettlement.self,
            envelope,
            purpose: "push-wake-approval-settle",
            localNodeID: localNodeID,
            keychain: keychain
        )
        guard settlement.hostNodeID == envelope.senderNodeID else { throw KeepTalkingClientError.notAuthorized }

        return settlement
    }

    @KeepTalkingOperation
    private static func decryptPushedPreferences(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> [KeepTalkingDirectTransactionDTO] {
        try await openSealedPush(
            database,
            KeepTalkingLenientList<KeepTalkingDirectTransactionDTO>.self,
            envelope,
            purpose: "push-wake-preferences",
            localNodeID: localNodeID,
            keychain: keychain
        ).elements
    }

    private static func openSealedPush<Payload: Decodable & Sendable>(
        _ database: any Database,
        _ type: Payload.Type,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        purpose: String,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> Payload {
        let payload = try await KeepTalkingCryptoActuator.decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            localNodeID: localNodeID,
            remoteNodeID: envelope.senderNodeID,
            keychain: keychain,
            purpose: purpose
        )(database)

        return try JSONDecoder().decode(Payload.self, from: payload)
    }
}
