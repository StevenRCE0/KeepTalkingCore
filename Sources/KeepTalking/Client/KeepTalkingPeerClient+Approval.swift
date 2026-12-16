#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    static let approvalAttempts = 3
    static let approvalAttemptTimeout: TimeInterval = 2

    public func answerApproval(card: UUID, contextID: UUID, on hostNodeID: UUID, approve: Bool) async throws {
        let result = try await askHost(hostNodeID, .answer(card: card, contextID: contextID, approve: approve))
        guard let error = result.error else { return }
        if result.state == (approve ? .fulfilled : .rejected) { return }

        throw KeepTalkingPeerClientError.approvalRefused(error)
    }

    public func approvalParameters(card: UUID, contextID: UUID, on hostNodeID: UUID) async throws -> [String: String] {
        let result = try await askHost(hostNodeID, .details(card: card, contextID: contextID))
        if let error = result.error { throw KeepTalkingPeerClientError.approvalRefused(error) }

        return result.parameters ?? [:]
    }

    public func setDeviceWakeHandles(_ handles: [KeepTalkingPushWakeHandle]) {
        let changed = state.withLockedValue { state in
            guard state.deviceWakeHandles != handles else { return false }
            state.deviceWakeHandles = handles
            return true
        }
        if changed { localStateChanged() }
    }

    func approvalAsked(_ ask: KeepTalkingApprovalAsk) {
        spawn { await $0.pushToOwners(.actionAuthorisation, kind: .action, sealing: ask, as: Self.askPurpose) }
    }

    func approvalSettled(_ settlement: KeepTalkingApprovalSettlement) {
        for nodeID in onlineOwners() {
            do {
                try send(KeepTalkingOwnedApprovalEnvelope.settled(settlement), to: nodeID)
            } catch {
                log("settle to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
            }
        }
        spawn {
            await $0.pushToOwners(
                .contextMessage,
                kind: .revocation,
                sealing: settlement,
                as: Self.settlePurpose
            )
        }
    }

    static let askPurpose = "push-wake-approval"
    static let settlePurpose = "push-wake-approval-settle"

    private func pushToOwners(
        _ purpose: KeepTalkingPushWakePurpose,
        kind: KeepTalkingPushWakeKind,
        sealing payload: some Encodable & Sendable,
        as sealPurpose: String
    ) async {
        let targets = state.withLockedValue { state in
            state.ownedStates.compactMap { nodeID, owned -> (UUID, KeepTalkingPushWakeHandle)? in
                guard
                    state.relationships[nodeID] == .owner,
                    let handle = owned.deviceWakeHandles?.first(where: { $0.purpose == purpose })
                else { return nil }
                return (nodeID, handle)
            }
        }
        guard !targets.isEmpty, let client = await deviceClient() else { return }

        for (nodeID, handle) in targets {
            do {
                try await withKeepTalkingClient(client.context) { kt in
                    guard let wakeService = kt.wakeService else { return }
                    let sealed = try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
                        try JSONEncoder().encode(payload),
                        recipientNodeID: nodeID,
                        purpose: sealPurpose
                    )(kt)
                    let outcome = try await wakeService.sendPushWake(kind, handle: handle, payload: sealed)
                    if !outcome.isAccepted {
                        self.log(
                            "\(sealPurpose) push to \(Self.short(nodeID)) refused: \(outcome.status) \(outcome.reason)")
                    }
                }
            } catch {
                log("\(sealPurpose) push to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
            }
        }
    }

    func receiveOwnedApproval(_ envelope: KeepTalkingOwnedApprovalEnvelope, from nodeID: UUID) async {
        switch envelope {
            case .result(let result):
                approvalResults.resolve(result.request, with: result)
            case .settled(let settlement):
                guard settlement.hostNodeID == nodeID else { return }
                signals.approvalSettlements.send(settlement)
            case .request(let id, let request):
                let result = await serveApproval(request, id: id, from: nodeID)
                do {
                    try send(KeepTalkingOwnedApprovalEnvelope.result(result), to: nodeID)
                } catch {
                    log("approval result to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
                }
        }
    }

    private func askHost(
        _ hostNodeID: UUID,
        _ request: KeepTalkingOwnedApprovalRequest
    ) async throws -> KeepTalkingOwnedApprovalResult {
        guard isOwner(hostNodeID) else { throw KeepTalkingPeerClientError.notOwnedDevice(hostNodeID) }
        for attempt in 1...Self.approvalAttempts {
            let id = UUID()
            do {
                return try await approvalResults.response(for: id, timeout: Self.approvalAttemptTimeout) {
                    try self.send(KeepTalkingOwnedApprovalEnvelope.request(id: id, request: request), to: hostNodeID)
                }
            } catch KeepTalkingPeerClientError.stopped {
                throw KeepTalkingPeerClientError.stopped
            } catch {
                log("approval to \(Self.short(hostNodeID)) attempt \(attempt) failed: \(error.localizedDescription)")
                try? state.withLockedValue({ $0.host })?.redial(hostNodeID)
            }
        }

        throw KeepTalkingPeerClientError.hostOffline(hostNodeID)
    }

    private func serveApproval(
        _ request: KeepTalkingOwnedApprovalRequest,
        id: UUID,
        from nodeID: UUID
    ) async -> KeepTalkingOwnedApprovalResult {
        let contextID: UUID
        switch request {
            case .answer(_, let context, _), .details(_, let context): contextID = context
        }
        guard let client = await executor(for: contextID) else {
            return .init(
                request: id, state: nil, parameters: nil,
                error: KeepTalkingPeerClientError.noExecutor.localizedDescription)
        }

        return await withKeepTalkingClient(client.context) { kt in
            switch request {
                case .answer(let card, _, let approve):
                    let state = await KeepTalkingActionsActuator.hostCardState(card)(kt)
                    guard state == .pending else {
                        return .init(
                            request: id, state: state, parameters: nil,
                            error: KeepTalkingClientError.invalidContinuationMessage.localizedDescription)
                    }
                    self.log("\(Self.short(nodeID)) \(approve ? "approved" : "denied") card \(Self.short(card))")
                    self.spawn { _ in
                        do {
                            try await KeepTalkingActionsActuator.answerApprovalCard(
                                card, approve: approve, decidedBy: nodeID)(kt)
                        } catch {
                            self.log("answer for card \(Self.short(card)) failed: \(error.localizedDescription)")
                        }
                    }
                    return .init(request: id, state: approve ? .fulfilled : .rejected, parameters: nil, error: nil)
                case .details(let card, _):
                    let state = await KeepTalkingActionsActuator.hostCardState(card)(kt)
                    guard state != nil else {
                        return .init(
                            request: id, state: nil, parameters: nil,
                            error: KeepTalkingClientError.invalidContinuationMessage.localizedDescription)
                    }
                    let parameters = await KeepTalkingActionsActuator.approvalCardParameters(card)(kt)
                    return .init(request: id, state: state, parameters: parameters ?? [:], error: nil)
            }
        }
    }
}
#endif
