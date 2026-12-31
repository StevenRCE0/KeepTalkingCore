import Foundation
import Testing

@testable import KeepTalkingSDK

@Suite(.serialized)
struct PushWakeTests {
    @Test("context push is sent while the recipient transport is still online")
    func contextPushDoesNotUseTransportLivenessAsVisibility() async throws {
        let fixture = try await ContextWakeFixture.make()
        let room = FakeMultiplexer()
        try await fixture.client.activate(on: room)
        room.current?.online([fixture.remoteNodeID])
        #expect(fixture.client.isNodeOnline(fixture.remoteNodeID))

        await withKeepTalkingClient(fixture.client) { kt in
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: fixture.context,
                message: KeepTalkingContextMessage(
                    context: fixture.context,
                    sender: .autonomous(name: "ai", node: fixture.localNodeID),
                    content: "Done"
                ),
                carriesAttachments: false
            )(kt)

            let sent = await fixture.wake.sent
            #expect(sent.map(\.kind) == [.context])
            #expect(sent.first?.handle == fixture.sealedHandle)
        }
    }

    @Test("the user's own devices default to no message or agent-reply pushes, and follow each device's own choice")
    func ownDevicesSkipped() async throws {
        let fixture = try await ContextWakeFixture.make(relationship: .owner)
        let typed = KeepTalkingContextMessage.Sender.node(node: fixture.localNodeID)
        let agent = KeepTalkingContextMessage.Sender.autonomous(name: "ai", node: fixture.localNodeID)

        // Default is approvals only, so neither typed messages nor agent replies push to another owned device.
        await fixture.wake(from: typed)
        await fixture.wake(from: agent)
        #expect(await fixture.wake.sent.isEmpty)

        // Changing the sender's own-device setting does not change what gets pushed to the other device.
        try await KeepTalkingPreferenceActuator.setOwnDeviceNotifications(
            .init(messages: true, agentReplies: true),
            for: fixture.localNodeID
        )(fixture.store.database)
        await fixture.wake(from: typed)
        await fixture.wake(from: agent)
        #expect(await fixture.wake.sent.isEmpty)

        // Enabling messages on the recipient owned device pushes typed messages only.
        try await KeepTalkingPreferenceActuator.setOwnDeviceNotifications(
            .init(messages: true, agentReplies: false),
            for: fixture.remoteNodeID
        )(fixture.store.database)
        await fixture.wake(from: typed)
        #expect(await fixture.wake.sent.count == 1)
        await fixture.wake(from: agent)
        #expect(await fixture.wake.sent.count == 1)

        // Enabling agent replies on the recipient owned device pushes agent replies too.
        try await KeepTalkingPreferenceActuator.setOwnDeviceNotifications(
            .init(messages: false, agentReplies: true),
            for: fixture.remoteNodeID
        )(fixture.store.database)
        await fixture.wake(from: typed)
        #expect(await fixture.wake.sent.count == 1)
        await fixture.wake(from: agent)
        #expect(await fixture.wake.sent.count == 2)
    }

    @Test("a message that fits rides the push whole, and the receiver stores it once")
    func fittingMessageRidesThePushWhole() async throws {
        let fixture = try await ContextWakeFixture.make()
        let message = KeepTalkingContextMessage(
            context: fixture.context,
            sender: .node(node: fixture.localNodeID),
            content: "See you at the studio at ten",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000)
        )

        try await withKeepTalkingClient(fixture.client) { kt in
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: fixture.context,
                message: message,
                carriesAttachments: false
            )(kt)

            let envelope = try #require(try await fixture.sentContextEnvelopes().first)
            let payload = try await fixture.open(envelope)
            guard case .message(let carried) = payload.track else {
                Issue.record("expected the message track, sent \(payload.track)")
                return
            }
            #expect(carried.id == message.id)
            #expect(carried.content == message.content)
            #expect(payload.imagePreviews == nil)

            let receiver = try await KeepTalkingInMemoryStore.make()
            let contextID = try fixture.context.requireID()
            try await KeepTalkingContext(id: contextID).save(on: receiver.database)
            let first = try #require(
                try await KeepTalkingPushWakePreviewResolver.resolve(
                    envelope,
                    in: contextID,
                    localNodeID: fixture.remoteNodeID,
                    on: receiver.database,
                    keychain: fixture.client.keychain
                )
            )
            #expect(first.storedMessage)
            #expect(first.body == message.content)
            #expect(first.messageID == message.id)

            let stored = try #require(
                try await KeepTalkingContextMessage.find(message.id, on: receiver.database)
            )
            #expect(stored.content == message.content)
            #expect(stored.sender == message.sender)
            #expect(stored.timestamp == message.timestamp)

            let second = try await KeepTalkingPushWakePreviewResolver.resolve(
                envelope,
                in: contextID,
                localNodeID: fixture.remoteNodeID,
                on: receiver.database,
                keychain: fixture.client.keychain
            )
            #expect(second?.storedMessage == false)
        }
    }

    @Test("a message too large for APNs, or one with attachments, rides the preview track")
    func oversizedOrAttachedMessageRidesThePreview() async throws {
        let fixture = try await ContextWakeFixture.make()
        let long = String(repeating: "长", count: 2_000)

        try await withKeepTalkingClient(fixture.client) { kt in
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: fixture.context,
                message: KeepTalkingContextMessage(
                    context: fixture.context,
                    sender: .node(node: fixture.localNodeID),
                    content: long
                ),
                carriesAttachments: false
            )(kt)
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: fixture.context,
                message: KeepTalkingContextMessage(
                    context: fixture.context,
                    sender: .node(node: fixture.localNodeID),
                    content: "photo"
                ),
                carriesAttachments: true
            )(kt)

            let envelopes = try await fixture.sentContextEnvelopes()
            #expect(envelopes.count == 2)
            for envelope in envelopes {
                #expect(try JSONEncoder().encode(envelope).count <= 4096 - 256)
                guard case .preview(let preview) = try await fixture.open(envelope).track else {
                    Issue.record("expected the preview track")
                    continue
                }
                #expect(preview.content.count <= 160)
            }
        }
    }

    @Test("a push the SFU refuses as too large is resent as the preview")
    func payloadTooLargeFallsBackToThePreview() async throws {
        let fixture = try await ContextWakeFixture.make()
        await fixture.wake.reply(with: [413, 200])

        try await withKeepTalkingClient(fixture.client) { kt in
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: fixture.context,
                message: KeepTalkingContextMessage(
                    context: fixture.context,
                    sender: .node(node: fixture.localNodeID),
                    content: "short"
                ),
                carriesAttachments: false
            )(kt)

            let envelopes = try await fixture.sentContextEnvelopes()
            #expect(envelopes.count == 2)
            guard envelopes.count == 2 else { return }
            if case .message = try await fixture.open(envelopes[0]).track {
            } else {
                Issue.record("expected the message track first")
            }
            if case .preview = try await fixture.open(envelopes[1]).track {
            } else {
                Issue.record("expected the preview track on retry")
            }
        }
    }

    @Test("deleting a message sends a sealed revocation for the rows that raised a wake")
    func deletingMessageRevokesItsContextWake() async throws {
        let fixture = try await ContextWakeFixture.make()
        let messageID = UUID()
        let thinkingID = UUID()
        try await KeepTalkingContextMessage(
            id: messageID,
            context: fixture.context,
            sender: .node(node: fixture.localNodeID),
            content: "wrong chat",
            timestamp: Date(timeIntervalSince1970: 1)
        ).save(on: fixture.store.database)
        try await KeepTalkingContextMessage(
            id: thinkingID,
            context: fixture.context,
            sender: .autonomous(name: "ai", node: fixture.localNodeID),
            content: "pondering",
            timestamp: Date(timeIntervalSince1970: 2),
            type: .thinking
        ).save(on: fixture.store.database)

        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingMessagingActuator.deleteMessages(
                [messageID, thinkingID], in: fixture.context.requireID())(kt)

            var attempts = 0
            while await fixture.wake.sent.isEmpty, attempts < 100 {
                attempts += 1
                try await Task.sleep(for: .milliseconds(20))
            }
            let sent = await fixture.wake.sent
            #expect(sent.map(\.kind) == [.revocation])
            let payload = try #require(sent.first?.payload)
            let wire = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            #expect(Array(wire.keys) == ["ciphertext"])
            let envelope = try JSONDecoder().decode(KeepTalkingPushWakeContextEnvelope.self, from: payload)
            #expect(!envelope.ciphertext.contains(messageID.uuidString))
            #expect(
                try await KeepTalkingPushWakePreviewResolver.revokedMessageIDs(
                    envelope,
                    in: fixture.context.requireID(),
                    keychain: fixture.client.keychain
                ) == [messageID]
            )
        }
    }

    @Test("a push names no context: the device finds it from the handle it minted")
    func contextComesFromTheMintedHandle() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let selfNodeID = UUID()
        let contextID = UUID()
        let handleID = UUID()
        let node = KeepTalkingNode(id: selfNodeID)
        node.contextWakeHandles = [
            KeepTalkingPushWakeHandle(id: UUID(), purpose: .contextMessage, contextID: UUID(), opaqueValue: "a"),
            KeepTalkingPushWakeHandle(id: handleID, purpose: .contextMessage, contextID: contextID, opaqueValue: "b"),
        ]
        try await node.save(on: store.database)

        let userInfo: [AnyHashable: Any] = ["kt_wake_handle": handleID.uuidString.lowercased()]
        let found = try await KeepTalkingPushWakePreviewResolver.contextID(
            forWakeHandle: try #require(KeepTalkingPushWakeHandle.id(from: userInfo)),
            localNodeID: selfNodeID,
            on: store.database
        )
        #expect(found == contextID)
        #expect(
            try await KeepTalkingPushWakePreviewResolver.contextID(
                forWakeHandle: UUID(),
                localNodeID: selfNodeID,
                on: store.database
            ) == nil
        )
    }

    @Test("minting batches scopes by eight and keeps each scope with its handle")
    func mintingKeepsScopesOnTheDevice() async throws {
        let wake = FakeWakeServer()
        let scopes = (0..<11).map { _ in
            KeepTalkingPushWakeMintScope(purpose: .contextMessage, contextID: UUID())
        }

        let handles = try await wake.service.mintPushWakeHandles(
            for: .apns(environment: .development, bundleID: "org.rcex.KeepTalkingApp", token: Data([1, 2])),
            scopes: scopes
        )

        #expect(await wake.mintBatches == [8, 3])
        #expect(handles.map(\.contextID) == scopes.map(\.contextID))
        #expect(Set(handles.map(\.id)).count == 11)
        #expect(handles.allSatisfy { $0.provider == .apns && $0.opaqueValue.hasPrefix("apns:") })
        #expect(handles.allSatisfy { $0.sealedHandle != nil })
    }

    @Test("a provider the SFU didn't configure throws the same error from minting and sending")
    func unconfiguredProviderThrowsOneError() async throws {
        let wake = FakeWakeServer()
        await wake.withoutProviders()
        let service = wake.service
        await #expect(throws: KeepTalkingPushWakeError.providerNotConfigured(.apns)) {
            try await service.mintPushWakeHandles(
                for: .apns(environment: .development, bundleID: "b", token: Data([1])),
                scopes: [KeepTalkingPushWakeMintScope(purpose: .contextMessage, contextID: UUID())]
            )
        }
        let handle = KeepTalkingPushWakeHandle(
            id: UUID(),
            purpose: .contextMessage,
            opaqueValue: "apns:" + Data([1, 2, 3]).base64EncodedString()
        )
        await #expect(throws: KeepTalkingPushWakeError.providerNotConfigured(.apns)) {
            try await service.sendPushWake(.context, handle: handle, payload: ["ciphertext": "x"])
        }
        #expect(
            throws: KeepTalkingPushWakeError.refused(status: 400, reason: "bad")
        ) {
            try KeepTalkingWakeFrame.Response.result(status: 400, reason: "bad")
                .mintedHandles(for: .apns(environment: .development, bundleID: "b", token: Data([1])))
        }
    }

    @Test("wake handles are taken from a sealed status only, never from a plain node record")
    func wakeHandlesComeOnlySealed() async throws {
        let fixture = try await ContextWakeFixture.make()
        let original = try #require(
            try await KeepTalkingNode.find(fixture.remoteNodeID, on: fixture.store.database)?.contextWakeHandles
        )

        let forged = KeepTalkingNode(id: fixture.remoteNodeID)
        forged.contextWakeHandles = [
            KeepTalkingPushWakeHandle(id: UUID(), purpose: .contextMessage, opaqueValue: "apns:Zm9yZ2Vk")
        ]
        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNode(forged)(kt)
            let blank = KeepTalkingNode(id: fixture.remoteNodeID)
            try await KeepTalkingNodesActuator.mergeDiscoveredNode(blank)(kt)
            #expect(
                try await KeepTalkingNode.find(fixture.remoteNodeID, on: fixture.store.database)?.contextWakeHandles
                    == original
            )

            try await KeepTalkingNodesActuator.mergeDiscoveredNode(forged, sealed: true)(kt)
            #expect(
                try await KeepTalkingNode.find(fixture.remoteNodeID, on: fixture.store.database)?.contextWakeHandles
                    == forged.contextWakeHandles
            )
        }
    }

    @Test("a published handle names its provider, and an unprefixed one can't be sent through")
    func handlesCarryTheirProvider() {
        let sealed = Data([7, 7, 7])
        let handle = KeepTalkingPushWakeHandle(
            id: UUID(),
            scope: KeepTalkingPushWakeMintScope(purpose: .contextMessage, contextID: UUID()),
            provider: .apns,
            sealed: sealed
        )
        #expect(handle.opaqueValue == "apns:" + sealed.base64EncodedString())
        #expect(handle.provider == .apns)
        #expect(handle.sealedHandle == sealed)

        let unprefixed = KeepTalkingPushWakeHandle(
            id: UUID(), purpose: .contextMessage, opaqueValue: sealed.base64EncodedString())
        #expect(unprefixed.provider == nil)
        #expect(unprefixed.sealedHandle == nil)
        let unknown = KeepTalkingPushWakeHandle(id: UUID(), purpose: .contextMessage, opaqueValue: "pigeon:BwcH")
        #expect(unknown.sealedHandle == nil)
    }

    @Test("wake frames match the SFU's wire format")
    func wakeFramesMatchTheWire() throws {
        let mint = try KeepTalkingWakeFrame.encode(
            .mint(
                purposes: [.contextMessage, .actionAuthorisation],
                address: .apns(environment: .production, bundleID: "ab", token: Data([0xAA, 0xBB]))
            )
        )
        #expect(mint == Data([0, 0, 0, 12, 0x51, 2, 1, 2, 0x01, 1, 2, 0x61, 0x62, 2, 0xAA, 0xBB]))

        let send = try KeepTalkingWakeFrame.encode(
            .send(kind: .revocation, provider: .apns, handle: Data([9, 9]), payload: Data("{}".utf8))
        )
        #expect(send == Data([0, 0, 0, 9, 0x52, 3, 0x01, 0, 2, 9, 9, 0x7B, 0x7D]))

        let id = UUID()
        var minted = Data([0x61, 1])
        minted.append(id.rfc4122Bytes)
        minted.append(contentsOf: [0, 3, 7, 7, 7])
        #expect(
            try KeepTalkingWakeFrame.decodeResponse(minted)
                == .minted([KeepTalkingWakeFrame.Minted(id: id, handle: Data([7, 7, 7]))])
        )
        #expect(
            try KeepTalkingWakeFrame.decodeResponse(Data([0x62, 0x01, 0x9A]) + Data("Unregistered".utf8))
                == .result(status: 410, reason: "Unregistered")
        )
    }
}

/// The SFU's end of a wake stream: answers each request as kt-sfu would and
/// records what was sent, so tests run the real service, codec and channel.
actor FakeWakeServer: KeepTalkingWakeStream {
    struct Sent {
        var kind: KeepTalkingPushWakeKind
        var handle: Data
        var payload: Data
    }

    private(set) var sent: [Sent] = []
    private(set) var mintBatches: [Int] = []
    private var statuses: [UInt16] = []
    private var configured = true
    private var pending = Data()

    nonisolated var service: KeepTalkingWakeService {
        KeepTalkingWakeService(relayURL: "https://relay.test", sfuEndpointID: nil, open: { self })
    }

    func reply(with statuses: [UInt16]) {
        self.statuses = statuses
    }

    func withoutProviders() {
        configured = false
    }

    func write(_ frame: Data) async throws {
        let bytes = [UInt8](frame)
        let body = Array(bytes[6...])
        switch bytes[4] {
            case KeepTalkingWakeFrame.Tag.mint:
                let count = Int(bytes[5])
                mintBatches.append(count)
                guard configured else { return answer(501, "apns") }
                var minted = Data([UInt8(count)])
                for _ in 0..<count {
                    minted.append(UUID().rfc4122Bytes)
                    let handle = Data(UUID().uuidString.utf8)
                    minted.appendBigEndian(UInt16(handle.count))
                    minted.append(handle)
                }
                pending.append(KeepTalkingWakeFrame.framed(tag: KeepTalkingWakeFrame.Tag.minted, body: minted))
            default:
                let length = Int(body[1]) << 8 | Int(body[2])
                sent.append(
                    Sent(
                        kind: KeepTalkingPushWakeKind(rawValue: bytes[5])!,
                        handle: Data(body[3..<3 + length]),
                        payload: Data(body[(3 + length)...])
                    )
                )
                guard configured else { return answer(501, "apns") }
                let status = statuses.isEmpty ? 200 : statuses.removeFirst()
                answer(status, status == 200 ? "" : "refused")
        }
    }

    func readExact(_ count: Int) async throws -> Data {
        defer { pending.removeFirst(count) }
        return Data(pending.prefix(count))
    }

    nonisolated func close() {}

    private func answer(_ status: UInt16, _ reason: String) {
        var body = Data()
        body.appendBigEndian(status)
        body.append(Data(reason.utf8))
        pending.append(KeepTalkingWakeFrame.framed(tag: KeepTalkingWakeFrame.Tag.result, body: body))
    }
}

/// A local node trusting one remote node with the context, whose device
/// holds a context wake handle, and a client whose wakes are recorded
/// rather than sent.
private struct ContextWakeFixture {
    let localNodeID: UUID
    let remoteNodeID: UUID
    let context: KeepTalkingContext
    let store: KeepTalkingInMemoryStore
    let client: KeepTalkingClient
    let wake: FakeWakeServer
    let sealedHandle = Data("sealed-handle".utf8)

    static func make(relationship: KeepTalkingRelationship = .trusted) async throws -> ContextWakeFixture {
        let localNodeID = UUID()
        let remoteNodeID = UUID()
        let contextID = UUID()
        let context = KeepTalkingContext(id: contextID)
        let localNode = KeepTalkingNode(id: localNodeID)
        let remoteNode = KeepTalkingNode(id: remoteNodeID)
        remoteNode.contextWakeHandles = [
            KeepTalkingPushWakeHandle(
                id: UUID(),
                purpose: .contextMessage,
                contextID: contextID,
                opaqueValue: "apns:" + Data("sealed-handle".utf8).base64EncodedString()
            )
        ]

        let store = try await KeepTalkingInMemoryStore.make()
        try await context.save(on: store.database)
        try await localNode.save(on: store.database)
        try await remoteNode.save(on: store.database)
        try await KeepTalkingNodeRelation(
            from: localNode,
            to: remoteNode,
            relationship: relationship
        ).save(on: store.database)

        let wake = FakeWakeServer()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: localNodeID
            ),
            identity: KeepTalkingIdentity(node: localNodeID, localStore: store),
            wakeService: wake.service
        )
        return ContextWakeFixture(
            localNodeID: localNodeID,
            remoteNodeID: remoteNodeID,
            context: context,
            store: store,
            client: client,
            wake: wake
        )
    }

    func wake(from sender: KeepTalkingContextMessage.Sender) async {
        await withKeepTalkingClient(client) { kt in
            await KeepTalkingTransferActuator.sendContextWakeNotificationsIfNeeded(
                for: context,
                message: KeepTalkingContextMessage(context: context, sender: sender, content: "Done"),
                carriesAttachments: false
            )(kt)
        }
    }

    func sentContextEnvelopes() async throws -> [KeepTalkingPushWakeContextEnvelope] {
        try await wake.sent.filter { $0.kind == .context }.map {
            try JSONDecoder().decode(KeepTalkingPushWakeContextEnvelope.self, from: $0.payload)
        }
    }

    func open(_ envelope: KeepTalkingPushWakeContextEnvelope) async throws -> KeepTalkingPushWakeContextPayload {
        let secret = try #require(
            try await client.keychain.get(.groupSecret(contextID: context.requireID()))
        )
        let plaintext = try KeepTalkingPreviewCrypto.decryptStringIfNeeded(envelope.ciphertext, secret: secret)
        return try JSONDecoder().decode(KeepTalkingPushWakeContextPayload.self, from: Data(plaintext.utf8))
    }
}
