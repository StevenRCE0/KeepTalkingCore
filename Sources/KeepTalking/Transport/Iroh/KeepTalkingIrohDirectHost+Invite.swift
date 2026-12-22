#if canImport(IrohLib)
import Foundation
import IrohLib

extension KeepTalkingIrohDirectHost {
    static let inviteALPN = Data("keeptalking/direct-invite/1".utf8)

    typealias InviteAnswerer = @Sendable (Data) async -> Data?

    struct InviteAddress: Codable, Sendable, Equatable {
        var endpointID: Data
        var relayURL: String?
        var addresses: [String]
    }

    final class InviteListener: @unchecked Sendable {
        let endpoint: Endpoint
        let address: InviteAddress
        let answer: InviteAnswerer
        var task: Task<Void, Never>?

        init(endpoint: Endpoint, address: InviteAddress, answer: @escaping InviteAnswerer) {
            self.endpoint = endpoint
            self.address = address
            self.answer = answer
        }
    }

    static func makeInviteKey() -> Data {
        SecretKey.generate().toBytes()
    }

    func openInvites(key: Data, answer: @escaping InviteAnswerer) async throws -> InviteAddress {
        let opening = try state.withLockedValue { state -> Task<InviteListener, any Error> in
            if state.isShutDown { throw DirectError.stopped }
            if let invites = state.invites { return invites }
            let invites = Task { try await self.bindInvites(key: key, answer: answer) }
            state.invites = invites
            return invites
        }
        do {
            return try await opening.value.address
        } catch {
            state.withLockedValue { if $0.invites == opening { $0.invites = nil } }
            throw error
        }
    }

    func closeInvites() async {
        guard
            let opening = state.withLockedValue({ state -> Task<InviteListener, any Error>? in
                defer { state.invites = nil }
                return state.invites
            }), let listener = try? await opening.value
        else { return }
        listener.task?.cancel()
        configuration.addressBook?.remove(listener.address.endpointID)
        try? await listener.endpoint.close()
        log("invite endpoint closed")
    }

    func inviteNetworkChanged() async {
        guard let listener = try? await state.withLockedValue({ $0.invites })?.value else { return }
        await listener.endpoint.networkChange()
    }

    /// An empty reply means the inviter refused the frame, so asking again won't help.
    func exchangeInvite(at address: InviteAddress, frame: Data) async throws -> Data {
        let endpoint = try await Endpoint.bind(
            options: EndpointOptions(
                preset: presetMinimal(),
                secretKey: SecretKey.generate().toBytes(),
                alpns: [],
                relayMode: try relayMode(address.relayURL)
            )
        )
        defer { Task { try? await endpoint.close() } }
        let addresses =
            address.addresses + (configuration.addressBook?.addresses(of: address.endpointID) ?? [])
        let timeout = configuration.dialTimeout + configuration.handshakeTimeout
        return try await withDetachedTimeout(timeout, onTimeout: { DirectError.dialTimedOut(timeout) }) {
            let connection = try await endpoint.connect(
                addr: EndpointAddr(
                    id: try EndpointId.fromBytes(bytes: address.endpointID),
                    relayUrl: address.relayURL,
                    addresses: addresses
                ),
                alpn: Self.inviteALPN
            )
            defer { try? connection.close(errorCode: Frame.CloseCode.normal.rawValue, reason: Data()) }
            let stream = try await connection.openBi()
            try await Self.writeInviteFrame(frame, to: stream.send())
            guard let reply = try await Self.readInviteFrame(stream.recv()) else {
                throw DirectError.inviteUnanswered
            }

            return reply
        }
    }

    private func bindInvites(key: Data, answer: @escaping InviteAnswerer) async throws -> InviteListener {
        let endpoint = try await Endpoint.bind(
            options: EndpointOptions(
                preset: presetMinimal(),
                secretKey: key,
                alpns: [Self.inviteALPN],
                relayMode: try relayMode(configuration.relayURL)
            )
        )
        if let relayURL = configuration.relayURL, let port = configuration.relayQUICPort {
            try? await endpoint.insertRelay(config: RelayConfig(url: relayURL, quicPort: port, authToken: nil))
        }
        let address = InviteAddress(
            endpointID: endpoint.id().toBytes(),
            relayURL: configuration.relayURL,
            addresses: endpoint.addr().directAddresses()
        )
        configuration.addressBook?.register(address.endpointID, addresses: address.addresses)
        let listener = InviteListener(endpoint: endpoint, address: address, answer: answer)
        listener.task = Task { [weak self] in
            while !Task.isCancelled, let incoming = await endpoint.acceptNext() {
                Task { await self?.serveInvite(incoming, answer: answer) }
            }
        }
        log("invite endpoint \(Self.short(address.endpointID)) open")
        return listener
    }

    private func serveInvite(_ incoming: Incoming, answer: @escaping InviteAnswerer) async {
        do {
            let accepting = try await incoming.accept()
            guard try await accepting.alpn() == Self.inviteALPN else { return }
            let connection = try await accepting.connect()
            let timeout = configuration.handshakeTimeout
            try await withDetachedTimeout(timeout, onTimeout: { DirectError.dialTimedOut(timeout) }) {
                let stream = try await connection.acceptBi()
                guard let frame = try await Self.readInviteFrame(stream.recv()), let reply = await answer(frame) else {
                    try? connection.close(
                        errorCode: Frame.CloseCode.notAllowed.rawValue,
                        reason: Data("not allowed".utf8)
                    )
                    return
                }
                try await Self.writeInviteFrame(reply, to: stream.send())
                _ = await connection.closed()
            }
        } catch {
            log("invite exchange failed: \(error.localizedDescription)")
        }
    }

    private func relayMode(_ relayURL: String?) throws -> RelayMode {
        try relayURL.map { try RelayMode.customFromUrls(urls: [$0]) } ?? .disabled()
    }

    private static func writeInviteFrame(_ frame: Data, to send: SendStream) async throws {
        var length = UInt32(frame.count).bigEndian
        try await send.writeAll(buf: Data(bytes: &length, count: 4) + frame)
        try await send.finish()
    }

    private static func readInviteFrame(_ recv: RecvStream) async throws -> Data? {
        guard let prefix = try await KeepTalkingIrohFraming.readPrefixOrEnd(recv) else { return nil }
        let length = Int(prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard length <= Frame.maxUntrustedFrameLength else {
            throw KeepTalkingIrohFraming.FramingError.frameTooLarge(bytes: length, limit: Frame.maxUntrustedFrameLength)
        }
        guard length > 0 else { return Data() }

        return try await recv.readExact(size: UInt32(length))
    }
}
#endif
