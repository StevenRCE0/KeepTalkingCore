#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    static let transactionSyncTimeout: TimeInterval = 15
    static let aliasTargetsDebounce: Duration = .milliseconds(500)

    public func publishTransactions(_ transactions: [KeepTalkingDirectTransactionDTO]) {
        publishTransactions(transactions, except: nil)
    }

    func publishTransactions(_ transactions: [KeepTalkingDirectTransactionDTO], except excluded: UUID?) {
        guard !transactions.isEmpty else { return }
        for owner in onlineOwners() where owner != excluded {
            transactionSet(with: owner).publish(transactions)
        }
    }

    /// Shares settings changed here. The push reaches devices with no link up.
    public func publishPreferences(_ preferences: [KeepTalkingDirectTransactionDTO]) {
        guard !preferences.isEmpty else { return }
        publishTransactions(preferences)
        spawn {
            await $0.pushToOwners(
                .contextMessage, kind: .revocation, sealing: preferences, as: Self.preferencesPurpose)
        }
    }

    func syncTransactions(with nodeID: UUID) async {
        guard isOwner(nodeID) else { return }
        let set = transactionSet(with: nodeID)
        do {
            let request = UUID()
            let digest = try await set.localDigest()
            let result = try await transactionDigestResults.response(
                for: request,
                timeout: Self.transactionSyncTimeout
            ) {
                try self.send(
                    KeepTalkingDirectTransactionSyncEnvelope.digest(request: request, digest: digest), to: nodeID)
            }
            guard let firstPage = result.firstPage else { return }
            try await set.absorb(
                firstPage: firstPage.elements,
                nextBefore: result.nextBefore,
                request: { KeepTalkingDirectTransactionPageRequest(before: $0) },
                dispatch: { request in
                    try await self.transactionPageResults.response(
                        for: request.request,
                        timeout: Self.transactionSyncTimeout
                    ) {
                        try self.send(KeepTalkingDirectTransactionSyncEnvelope.pageRequest(request), to: nodeID)
                    }
                }
            )
            log("transactions reconciled with \(Self.short(nodeID))")
        } catch {
            log("transaction sync with \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    func receiveTransactionSync(_ envelope: KeepTalkingDirectTransactionSyncEnvelope, from nodeID: UUID) async {
        let set = transactionSet(with: nodeID)
        do {
            switch envelope {
                case .digest(let request, let digest):
                    let page = try await set.firstPage(unlessMatching: digest)
                    let result = KeepTalkingDirectTransactionDigestResult(
                        request: request,
                        firstPage: (page?.items).map(KeepTalkingLenientList.init),
                        nextBefore: page?.nextBefore
                    )
                    try send(KeepTalkingDirectTransactionSyncEnvelope.digestResult(result), to: nodeID)
                case .pageRequest(let request):
                    let page = try await set.page(before: request.before)
                    let result = KeepTalkingDirectTransactionPageResult(
                        request: request.request,
                        page: KeepTalkingLenientList(page.items),
                        nextBefore: page.nextBefore
                    )
                    try send(KeepTalkingDirectTransactionSyncEnvelope.pageResult(result), to: nodeID)
                case .digestResult(let result):
                    transactionDigestResults.resolve(result.request, with: result)
                case .pageResult(let result):
                    transactionPageResults.resolve(result.request, with: result)
                case .push(let transactions):
                    try await set.merge(transactions.elements)
            }
        } catch {
            log("transaction sync from \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    func seedTransactions() async {
        do {
            let database = localStore.database
            var seeded = 0
            for context in try await KeepTalkingContext.query(on: database).all() {
                guard let contextID = context.id,
                    let secret = try await keychain.get(.groupSecret(contextID: contextID)), !secret.isEmpty
                else { continue }
                if try await KeepTalkingDirectTransactionActuator.seedDirectTransaction(
                    .contextMembership(contextID: contextID, member: true),
                    by: localNodeID
                )(database) != nil {
                    seeded += 1
                }
                let name = try await KeepTalkingNodesActuator.alias(for: .context(contextID))(database)
                if let name = KeepTalkingMapping.normalizeOptional(name),
                    try await KeepTalkingDirectTransactionActuator.seedDirectTransaction(
                        .contextName(contextID: contextID, name: name),
                        by: localNodeID
                    )(database) != nil
                {
                    seeded += 1
                }
            }
            seeded += try await KeepTalkingNodesActuator.seedAliases(by: localNodeID)(database)
            if seeded > 0 { log("seeded \(seeded) transaction(s)") }
        } catch {
            log("seeding transactions failed: \(error.localizedDescription)")
        }
    }

    func processUnappliedTransactions() async {
        do {
            let database = localStore.database
            var missing: [UUID: UUID] = [:]
            for transaction in try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(database) {
                switch transaction.body {
                    case .contextName(let contextID, _):
                        if try await KeepTalkingDirectTransactionActuator
                            .applyDirectTransaction(transaction, to: localNodeID)(database)
                        {
                            signals.ownedContextChanges.send(.renamed(contextID))
                        }
                    case .contextMembership(let contextID, let member):
                        let held = try await KeepTalkingContext.find(contextID, on: database) != nil
                        switch (member, held) {
                            case (true, true), (false, false):
                                try await KeepTalkingDirectTransactionActuator
                                    .markDirectTransactionApplied(transaction)(database)
                            case (true, false):
                                missing[contextID] = transaction.versionWriter
                            case (false, true):
                                signals.ownedContextChanges.send(.left(contextID))
                        }
                    case .preference:
                        if try await KeepTalkingDirectTransactionActuator
                            .applyDirectTransaction(transaction, to: localNodeID)(database)
                        {
                            signals.preferenceChanges.send(())
                        }
                    case .alias(let change):
                        try await applyAliasChange(change, in: transaction)
                }
            }
            requestSecrets(for: missing)
        } catch {
            log("applying transactions failed: \(error.localizedDescription)")
        }
    }

    private func applyAliasChange(
        _ change: KeepTalkingAliasChange,
        in transaction: KeepTalkingDirectTransactionDTO
    ) async throws {
        guard
            try await KeepTalkingDirectTransactionActuator.applyDirectTransaction(
                transaction,
                to: localNodeID,
                blobStore: identity.blobStore
            )(localStore.database)
        else { return }
        signals.aliasChanges.send(change)
    }

    /// An alias can arrive before the person or conversation it is for. Those are tried again when one is stored.
    func applyWaitingAliases() {
        let watched: Set = [KeepTalkingNode.schema, KeepTalkingContext.schema]
        let subscription = localStore.rowLog.writes.observe { [weak self] written in
            guard written.touches(watched) else { return }
            self?.targetsChanged()
        }
        state.withLockedValue { $0.aliasTargetsSubscription = subscription }
    }

    private func targetsChanged() {
        let schedule = state.withLockedValue { state -> Bool in
            guard !state.stopped, !state.aliasTargetsPending else { return false }
            state.aliasTargetsPending = true
            return true
        }
        guard schedule else { return }
        spawn { client in
            try? await Task.sleep(for: Self.aliasTargetsDebounce)
            client.state.withLockedValue { $0.aliasTargetsPending = false }
            do {
                let waiting = try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(
                    client.localStore.database)
                for transaction in waiting {
                    guard case .alias(let change) = transaction.body else { continue }
                    try await client.applyAliasChange(change, in: transaction)
                }
            } catch {
                client.log("applying waiting aliases failed: \(error.localizedDescription)")
            }
        }
    }

    func wantedJoins() async throws -> Set<UUID> {
        Set(
            try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(localStore.database)
                .compactMap { transaction in
                    guard case .contextMembership(let contextID, true) = transaction.body else { return nil }
                    return contextID
                }
        )
    }

    private func requestSecrets(for missing: [UUID: UUID]) {
        let owners = onlineOwners().sorted { $0.uuidString < $1.uuidString }
        guard let fallback = owners.first, !missing.isEmpty else { return }
        let byOwner = Dictionary(grouping: missing.keys) { contextID in
            missing[contextID].flatMap { owners.contains($0) ? $0 : nil } ?? fallback
        }
        for (owner, contextIDs) in byOwner {
            let sorted = contextIDs.sorted { $0.uuidString < $1.uuidString }
            for start in stride(from: 0, to: sorted.count, by: Self.maxJoinsPerRequest) {
                let chunk = Array(sorted[start..<min(start + Self.maxJoinsPerRequest, sorted.count)])
                do {
                    try send(KeepTalkingOwnedContextJoinRequest(contextIDs: chunk), to: owner)
                    log("asked \(Self.short(owner)) to join \(chunk.count) conversation(s)")
                } catch {
                    log("asking \(Self.short(owner)) to join failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func transactionSet(
        with nodeID: UUID
    ) -> KeepTalkingSyncSet<KeepTalkingDirectTransactionDTO, String> {
        let database = localStore.database
        return KeepTalkingSyncSet(
            items: { try await KeepTalkingDirectTransactionActuator.directTransactions()(database) },
            cursor: { $0.subject },
            digest: { KeepTalkingDirectTransactionDigest.digest(of: $0) },
            merge: { [weak self] incoming in
                let adopted =
                    try await KeepTalkingDirectTransactionActuator
                    .mergeDirectTransactions(incoming)(database)
                guard let self, !adopted.isEmpty else { return }
                self.log("adopted \(adopted.count) transaction(s) from \(Self.short(nodeID))")
                self.publishTransactions(adopted, except: nodeID)
                await self.processUnappliedTransactions()
            },
            send: { [weak self] transactions in
                guard let self else { return }
                do {
                    try self.send(
                        KeepTalkingDirectTransactionSyncEnvelope.push(KeepTalkingLenientList(transactions)), to: nodeID)
                } catch {
                    self.log("pushing transactions to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
                }
            }
        )
    }
}
#endif
