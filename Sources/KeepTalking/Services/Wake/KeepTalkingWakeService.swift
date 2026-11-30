import Foundation

/// The SFU's push wake service (`keeptalking/wake/1`), reached through the
/// relay the SFU sits behind. It mints wake handles for this device and sends
/// wakes through other devices' handles. A client takes one beside its
/// transport; without one it sends no pushes.
///
/// Every provider is optional on the SFU: one it hasn't configured throws
/// ``KeepTalkingPushWakeError/providerNotConfigured(_:)`` from minting and
/// sending alike.
public final class KeepTalkingWakeService: Sendable {
    static let maxPurposesPerMint = 8

    public let relayURL: String
    /// The SFU's endpoint id (hex). Nil looks it up at `<relay>/kt/sfu`.
    public let sfuEndpointID: String?

    private let channel = KeepTalkingWakeChannel()
    private let open: @Sendable () async throws -> any KeepTalkingWakeStream
    private let close: @Sendable () async -> Void

    init(
        relayURL: String,
        sfuEndpointID: String?,
        open: @escaping @Sendable () async throws -> any KeepTalkingWakeStream,
        close: @escaping @Sendable () async -> Void = {}
    ) {
        self.relayURL = relayURL
        self.sfuEndpointID = sfuEndpointID
        self.open = open
        self.close = close
    }

    /// Mints one handle per scope for the device at `address`. The scopes stay
    /// on this device: the service sees purposes only.
    public func mintPushWakeHandles(
        for address: KeepTalkingPushAddress,
        scopes: [KeepTalkingPushWakeMintScope]
    ) async throws -> [KeepTalkingPushWakeHandle] {
        var handles: [KeepTalkingPushWakeHandle] = []
        for start in stride(from: 0, to: scopes.count, by: Self.maxPurposesPerMint) {
            let batch = Array(scopes[start..<min(start + Self.maxPurposesPerMint, scopes.count)])
            let minted = try await channel.exchange(.mint(purposes: batch.map(\.purpose), address: address), open: open)
                .mintedHandles(for: address)
            guard minted.count == batch.count else { throw KeepTalkingPushWakeError.badHandle }
            handles += zip(batch, minted).map { scope, minted in
                KeepTalkingPushWakeHandle(
                    id: minted.id, scope: scope, provider: address.provider, sealed: minted.handle)
            }
        }
        return handles
    }

    func sendPushWake(
        _ kind: KeepTalkingPushWakeKind,
        handle: KeepTalkingPushWakeHandle,
        payload: some Encodable
    ) async throws -> KeepTalkingPushWakeOutcome {
        guard let provider = handle.provider, let sealed = handle.sealedHandle else {
            throw KeepTalkingPushWakeError.badHandle
        }
        let request = KeepTalkingWakeFrame.Request.send(
            kind: kind,
            provider: provider,
            handle: sealed,
            payload: try JSONEncoder().encode(payload)
        )
        return try await channel.exchange(request, open: open).sendOutcome(for: provider)
    }

    public func shutdown() async {
        await close()
    }
}
