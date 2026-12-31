#if canImport(IrohLib)
import FluentKit
import Foundation

extension KeepTalkingPeerClient {
    static let mutationTimeout: TimeInterval = 15
    static let approvalAttempts = 3
    static let approvalAttemptTimeout: TimeInterval = 2

    public func mutate(_ mutation: KeepTalkingRemoteActionMutation, on hostNodeID: UUID) async throws {
        if case .answerApproval = mutation {
            try await askPersistently(hostNodeID) { .mutate(id: $0, mutation: mutation) }
        } else {
            try await ask(hostNodeID, timeout: Self.mutationTimeout) { .mutate(id: $0, mutation: mutation) }
        }
    }

    public func approvalParameters(card: UUID, contextID: UUID, on hostNodeID: UUID) async throws -> [String: String] {
        let parameters =
            try await askPersistently(hostNodeID) { .approvalParameters(id: $0, card: card, contextID: contextID) }
            .parameters ?? [:]
        await KeepTalkingActionsActuator.keepCallParameters(parameters, for: card)(identity)

        return parameters
    }

    @discardableResult
    private func ask(
        _ hostNodeID: UUID,
        timeout: TimeInterval,
        _ envelope: @Sendable (_ id: UUID) -> KeepTalkingRemoteActionEnvelope
    ) async throws -> KeepTalkingRemoteActionResult {
        guard isOwner(hostNodeID) else { throw KeepTalkingPeerClientError.notOwnedDevice(hostNodeID) }
        let id = UUID()
        let request = envelope(id)
        let result = try await remoteActionResults.response(for: id, timeout: timeout) {
            try self.send(request, to: hostNodeID)
        }
        if let reason = result.error { throw KeepTalkingPeerClientError.remoteActionRefused(reason) }

        return result
    }

    /// For questions someone is waiting on, which are safe to ask twice.
    @discardableResult
    private func askPersistently(
        _ hostNodeID: UUID,
        _ envelope: @Sendable (_ id: UUID) -> KeepTalkingRemoteActionEnvelope
    ) async throws -> KeepTalkingRemoteActionResult {
        for attempt in 1...Self.approvalAttempts {
            do {
                return try await ask(hostNodeID, timeout: Self.approvalAttemptTimeout, envelope)
            } catch KeepTalkingPeerClientError.notStarted {
                break
            } catch let error as KeepTalkingPeerClientError {
                throw error
            } catch {
                log("approval to \(Self.short(hostNodeID)) attempt \(attempt) failed: \(error.localizedDescription)")
                try? state.withLockedValue({ $0.host })?.redial(hostNodeID)
            }
        }

        throw KeepTalkingPeerClientError.hostOffline(hostNodeID)
    }

    func receiveRemoteAction(_ envelope: KeepTalkingRemoteActionEnvelope, from nodeID: UUID) async {
        switch envelope {
            case .result(let result):
                remoteActionResults.resolve(result.request, with: result)
            case .approvalSettled(let settlement):
                guard settlement.hostNodeID == nodeID else { return }
                signals.approvalSettlements.send(settlement)
            case .mutate(let id, let mutation):
                await answer(id, from: nodeID, asking: Self.describe(mutation)) {
                    try await self.apply(mutation, from: nodeID)
                    return nil
                }
            case .approvalParameters(let id, let card, let contextID):
                await answer(id, from: nodeID, asking: "read card \(Self.short(card))") {
                    try await withKeepTalkingClient(self.approvalExecutor(contextID)) { kt in
                        guard await KeepTalkingActionsActuator.hostCardState(card)(kt) != nil else {
                            throw KeepTalkingClientError.invalidContinuationMessage
                        }
                        return await KeepTalkingActionsActuator.approvalCardParameters(card)(kt)
                    }
                }
        }
    }

    private func answer(
        _ id: UUID,
        from nodeID: UUID,
        asking question: String,
        _ work: () async throws -> [String: String]?
    ) async {
        var result = KeepTalkingRemoteActionResult(request: id)
        do {
            result.parameters = try await work()
        } catch {
            result.error = error.localizedDescription
        }
        log("\(Self.short(nodeID)) asked to \(question): \(result.error ?? "done")")
        do {
            try send(KeepTalkingRemoteActionEnvelope.result(result), to: nodeID)
        } catch {
            log("remote action result to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    private func approvalExecutor(_ contextID: UUID) async throws -> KeepTalkingClient {
        guard let client = await executor(for: contextID) else { throw KeepTalkingPeerClientError.noExecutor }

        return client
    }

    private func apply(_ mutation: KeepTalkingRemoteActionMutation, from nodeID: UUID) async throws {
        switch mutation {
            case .grant(let actionID, let granteeID, let contextID, let permission):
                try await requireHosted(actionID)
                try await KeepTalkingActionsActuator.grantActionPermission(
                    actionID: actionID,
                    toNodeID: granteeID,
                    scope: contextID.map { .context(KeepTalkingContext(id: $0)) } ?? .all,
                    grantScope: permission
                )(identity)
            case .revoke(let actionID, let granteeID, let contextID):
                try await requireHosted(actionID)
                try await KeepTalkingActionsActuator.revokeActionPermission(
                    actionID: actionID,
                    fromNodeID: granteeID,
                    context: contextID.map { KeepTalkingContext(id: $0) }
                )(identity)
            case .revokeGrant(let grantID, let contextID):
                try await requireHosted(grant: grantID)
                if let contextID {
                    try await KeepTalkingActionsActuator.revokeContextFromGrant(
                        grantID: grantID, contextID: contextID)(identity)
                } else {
                    try await KeepTalkingActionsActuator.revokeActionPermissionGrant(grantID: grantID)(identity)
                }
            case .setGrantPermission(let grantID, let permission):
                try await requireHosted(grant: grantID)
                try await KeepTalkingActionsActuator.updateGrantPermission(
                    grantID: grantID, grantScope: permission)(identity)
            case .setDisabled(let actionID, let disabled):
                try await KeepTalkingActionsActuator.modifyAction(actionID: actionID, disabled: disabled)(identity)
                signals.hostedActionChanges.send(actionID)
            case .setBlockingAuthorisation(let actionID, let blocking):
                guard blocking || !KeepTalkingActionsActuator.requiresBlockingAuthorisation else {
                    throw KeepTalkingClientError.blockingAuthorisationRequired
                }
                try await KeepTalkingActionsActuator.modifyAction(
                    actionID: actionID, blockingAuthorisation: blocking)(identity)
                signals.hostedActionChanges.send(actionID)
            case .stopExecution(let requestID):
                KeepTalkingActionsActuator.stopActionRun(requestID)(identity)
            case .answerApproval(let card, let contextID, let answer):
                try await withKeepTalkingClient(approvalExecutor(contextID)) { kt in
                    do {
                        try await KeepTalkingActionsActuator.answerApprovalCard(
                            card, with: answer, decidedBy: nodeID)(kt)
                    } catch {
                        // A repeat of an answer that already got through.
                        guard await KeepTalkingActionsActuator.hostCardState(card)(kt) == answer.cardState else {
                            throw error
                        }
                    }
                }
                return
        }
        await sendOwnedState(to: nodeID)
    }

    private func requireHosted(_ actionID: UUID) async throws {
        guard let action = try await KeepTalkingAction.find(actionID, on: localStore.database),
            action.$node.id == localNodeID
        else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }
    }

    private func requireHosted(grant grantID: UUID) async throws {
        guard let row = try await KeepTalkingNodeRelationActionRelation.find(grantID, on: localStore.database) else {
            throw KeepTalkingClientError.missingActionGrant(grantID)
        }
        try await requireHosted(row.$action.id)
    }

    private static func describe(_ mutation: KeepTalkingRemoteActionMutation) -> String {
        switch mutation {
            case .grant(let actionID, let nodeID, let contextID, _):
                return "grant \(short(actionID)) to \(short(nodeID))" + (contextID.map { " in \(short($0))" } ?? "")
            case .revoke(let actionID, let nodeID, let contextID):
                return "revoke \(short(actionID)) from \(short(nodeID))" + (contextID.map { " in \(short($0))" } ?? "")
            case .revokeGrant(let grantID, let contextID):
                return "revoke grant \(short(grantID))" + (contextID.map { " in \(short($0))" } ?? "")
            case .setGrantPermission(let grantID, _):
                return "change grant \(short(grantID))"
            case .setDisabled(let actionID, let disabled):
                return "\(disabled ? "disable" : "enable") \(short(actionID))"
            case .setBlockingAuthorisation(let actionID, let blocking):
                return "make \(short(actionID)) \(blocking ? "ask first" : "run without asking")"
            case .stopExecution(let requestID):
                return "stop call \(short(requestID))"
            case .answerApproval(let card, _, let answer):
                return "answer \(answer.rawValue) to card \(short(card))"
        }
    }
}
#endif
