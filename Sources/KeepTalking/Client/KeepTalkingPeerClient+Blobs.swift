#if canImport(IrohLib)
import Foundation

/// Runs the conversations' blob exchange over the direct links to the user's other devices.
extension KeepTalkingPeerClient: KeepTalkingBlobExchangeContext {
    public var contextID: UUID { Self.noContext }
    public var onLog: KeepTalkingClient.LogHandler? { { [weak self] in self?.log($0) } }

    public func send(_ envelope: any KeepTalkingEnvelope) throws {
        if let nodeID = envelope.targetPeerNodeID { return try send(envelope, to: nodeID) }
        for nodeID in onlineOwners() { try? send(envelope, to: nodeID) }
    }

    @discardableResult
    public func trackBackgroundTask(
        priority: TaskPriority?, _ operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        spawn { _ in await operation() }
    }

    public func blobArrived(_ blobID: String, in contextID: UUID) {
        spawn { client in
            _ = try? await KeepTalkingTransferActuator.pruneStrayBlobs(
                among: [blobID], blobStore: client.identity.blobStore)(client.localStore.database)
            client.signals.blobArrivals.send(blobID)
        }
    }

    func requestImages(of appearance: KeepTalkingMappingAppearance?) async {
        await KeepTalkingTransferActuator.requestBlobsIfMissing(appearance?.blobIDs ?? [], in: contextID)(self)
    }

    func requestMissingAliasImages() async {
        guard let claimed = try? await KeepTalkingBlobClaim.claimedByMappings(on: localStore.database) else { return }
        await identity.blobPulls.forgetAnnouncements(in: contextID)
        await KeepTalkingTransferActuator.requestBlobsIfMissing(claimed, in: contextID)(self)
    }
}
#endif
