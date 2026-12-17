import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func ownScopedAlias(_ kt: any KeepTalkingReceivingContext) async throws -> KeepTalkingSharedAlias {
        try await KeepTalkingNodesActuator.outgoingScopedAlias(
            in: kt.config.contextID,
            localNodeID: kt.config.node,
            revision: KeepTalkingNodeStatus.nextRevision()
        )(kt.database)
    }

    @KeepTalkingOperation
    private static func ownAliasPush(_ kt: any KeepTalkingReceivingContext) async throws
        -> KeepTalkingContextSyncAliasPush
    {
        KeepTalkingContextSyncAliasPush(
            context: kt.config.contextID,
            origin: kt.config.node,
            alias: try await ownScopedAlias()(kt)
        )
    }

    @KeepTalkingOperation(.public)
    private static func publishOwnAliases(_ kt: any KeepTalkingReceivingContext) async {
        do {
            try KeepTalkingTransferActuator.sendEnvelope(
                KeepTalkingContextSyncEnvelope.aliasPush(try await ownAliasPush()(kt))
            )(kt)
            try await broadcastCurrentNodeStatus(
                in: try await KeepTalkingContextActuator.requireContext(
                    kt.config.contextID
                )(kt.database)
            )(kt)
        } catch {
            kt.debug("alias publish failed error=\(error.localizedDescription)")
        }
    }

    @KeepTalkingOperation(.public)
    private static func republishNodeStatus(_ kt: any KeepTalkingReceivingContext) async {
        do {
            try await broadcastCurrentNodeStatus(
                in: try await KeepTalkingContextActuator.requireContext(
                    kt.config.contextID
                )(kt.database)
            )(kt)
        } catch {
            kt.debug("node status republish failed error=\(error.localizedDescription)")
        }
    }

    // MARK: - What comes in

    @KeepTalkingOperation
    private static func receiveScopedAlias(
        _ kt: any KeepTalkingReceivingContext,
        _ alias: KeepTalkingSharedAlias,
        from nodeID: UUID
    ) async throws {
        var alias = alias
        alias.contextID = kt.config.contextID
        if try await receiveSharedAlias(kt, alias, from: nodeID) { await requestAvatar(of: alias)(kt) }
    }

    @KeepTalkingOperation
    private static func requestAvatar(
        _ kt: any KeepTalkingReceivingContext,
        of alias: KeepTalkingSharedAlias
    ) async {
        guard let blobIDs = alias.appearance?.blobIDs, !blobIDs.isEmpty else { return }
        await KeepTalkingTransferActuator.requestBlobsIfMissing(blobIDs, in: kt.config.contextID)(kt)
    }

    /// False when it changed nothing.
    @discardableResult
    @KeepTalkingOperation
    private static func receiveGlobalAlias(
        _ kt: any KeepTalkingActionContext & KeepTalkingBlobContext,
        _ alias: KeepTalkingSharedAlias,
        from nodeID: UUID
    ) async throws -> Bool {
        let trusted = try await KeepTalkingNodeRelation.query(on: kt.database)
            .filter(\.$from.$id == kt.node)
            .filter(\.$to.$id == nodeID)
            .all()
            .contains { $0.relationship.isTrustedOrOwner }
        guard trusted else { return false }
        var alias = alias
        alias.contextID = nil
        return try await receiveSharedAlias(kt, alias, from: nodeID)
    }

    private static func receiveSharedAlias(
        _ kt: any KeepTalkingActionContext & KeepTalkingBlobContext,
        _ alias: KeepTalkingSharedAlias,
        from nodeID: UUID
    ) async throws -> Bool {
        let database = kt.database
        guard nodeID != kt.node else { return false }
        try await KeepTalkingNode.findOrCreate(nodeID, on: database)
        if let contextID = alias.contextID {
            _ = try await KeepTalkingContextActuator.requireContext(contextID)(database)
        }
        guard
            try await KeepTalkingNodesActuator.applySharedAlias(
                alias,
                from: nodeID,
                blobStore: kt.blobStore
            )(database)
        else { return false }
        kt.mappingChanges.send(())
        return true
    }

    /// The avatars of suggestions kept here — shared in this context, or
    /// globally — whose blobs haven't arrived.
    @KeepTalkingOperation
    private static func missingSuggestionAvatarBlobIDs(_ kt: any KeepTalkingReceivingContext) async throws -> Set<
        String
    > {
        let database = kt.database
        let rows = try await KeepTalkingMapping.query(on: database)
            .filter(\.$kind, .equal, .alias)
            .filter(\.$deletedAt == nil)
            .filter(\.$suggestion != nil)
            .group(.or) { group in
                group.filter(\.$scopeContext.$id == kt.config.contextID)
                group.filter(\.$scopeContext.$id == nil)
            }
            .all()
        var missing = Set<String>()
        for blobID in Set(rows.flatMap { $0.suggestion?.alias.appearance?.blobIDs ?? [] }) {
            if try await !KeepTalkingTransferActuator.isBlobReady(blobID: blobID)(kt) {
                missing.insert(blobID)
            }
        }

        return missing
    }
}

extension KeepTalkingNodesActuator {
    // MARK: - Sharing the local node's alias

    @KeepTalkingOperation(.public)
    private static func aliasSharing(
        _ database: any Database,
        in contextID: UUID,
        localNodeID: UUID
    ) async throws -> KeepTalkingContextAliasSharing {
        let target = KeepTalkingMappingTarget.node(localNodeID)
        let global = try await liveAliasRow(database, for: target, scopeContextID: nil)
        let scoped = try await liveAliasRow(database, for: target, scopeContextID: contextID)
        let rowIDs = [global?.id, scoped?.id].compactMap { $0 }
        let decisions = try await KeepTalkingContextWiseAliasRelation.query(on: database)
            .filter(\.$context.$id == contextID)
            .filter(\.$alias.$id ~~ rowIDs)
            .all()
        func decision(for row: KeepTalkingMapping?) -> Bool? {
            guard let id = row?.id else { return nil }
            return decisions.first { $0.$alias.id == id }?.isShared
        }
        return KeepTalkingContextAliasSharing(
            hasGlobal: global.map { !$0.isVacant } ?? false,
            hasScoped: scoped.map { !$0.isVacant } ?? false,
            global: decision(for: global),
            scoped: decision(for: scoped)
        )
    }

    @KeepTalkingOperation(.public)
    private static func setAliasShared(
        _ database: any Database,
        _ shared: Bool,
        _ layer: KeepTalkingAliasLayer,
        in contextID: UUID,
        localNodeID: UUID
    ) async throws {
        guard
            let row = try await liveAliasRow(
                database,
                for: .node(localNodeID),
                scopeContextID: layer == .global ? nil : contextID
            ),
            let aliasID = row.id
        else {
            throw KeepTalkingMappingError.missingAlias
        }
        if let existing = try await KeepTalkingContextWiseAliasRelation.query(on: database)
            .filter(\.$context.$id == contextID)
            .filter(\.$alias.$id == aliasID)
            .first()
        {
            guard existing.isShared != shared else { return }
            existing.isShared = shared
            try await existing.save(on: database)
        } else {
            try await KeepTalkingContextWiseAliasRelation(
                contextID: contextID,
                aliasID: aliasID,
                isShared: shared
            )
            .create(on: database)
        }
    }

    // MARK: - Outgoing aliases

    @KeepTalkingOperation
    private static func outgoingScopedAlias(
        _ database: any Database,
        in contextID: UUID,
        localNodeID: UUID,
        revision: UInt64
    ) async throws -> KeepTalkingSharedAlias {
        let sharing = try await aliasSharing(in: contextID, localNodeID: localNodeID)(database)
        guard sharing.sharesScoped,
            let row = try await liveAliasRow(
                database,
                for: .node(localNodeID),
                scopeContextID: contextID
            )
        else {
            return KeepTalkingSharedAlias(
                contextID: contextID,
                name: nil,
                appearance: nil,
                revision: revision
            )
        }
        return KeepTalkingSharedAlias(
            contextID: contextID,
            name: row.value,
            appearance: row.appearance,
            revision: revision
        )
    }

    @KeepTalkingOperation
    private static func ownedGlobalAlias(
        _ database: any Database,
        localNodeID: UUID,
        revision: UInt64
    ) async throws -> KeepTalkingSharedAlias {
        let row = try await liveAliasRow(database, for: .node(localNodeID), scopeContextID: nil)
        return KeepTalkingSharedAlias(
            contextID: nil,
            name: row?.value,
            appearance: row?.appearance,
            revision: revision
        )
    }

    @KeepTalkingOperation
    private static func outgoingGlobalAlias(
        _ database: any Database,
        in contextID: UUID,
        localNodeID: UUID,
        revision: UInt64
    ) async throws -> KeepTalkingSharedAlias? {
        let sharing = try await aliasSharing(in: contextID, localNodeID: localNodeID)(database)
        guard sharing.hasGlobal else {
            return KeepTalkingSharedAlias(
                contextID: nil,
                name: nil,
                appearance: nil,
                revision: revision
            )
        }
        guard sharing.sharesGlobal,
            let row = try await liveAliasRow(
                database,
                for: .node(localNodeID),
                scopeContextID: nil
            )
        else { return nil }
        return KeepTalkingSharedAlias(
            contextID: nil,
            name: row.value,
            appearance: row.appearance,
            revision: revision
        )
    }

    private static func liveAliasRow(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID?
    ) async throws -> KeepTalkingMapping? {
        try await queryMappings(for: target, scopeContextID: scopeContextID)(database)
            .filter(\.$kind, .equal, .alias)
            .first()
    }

    // MARK: - Suggestions from other nodes

    @discardableResult
    @KeepTalkingOperation
    private static func applySharedAlias(
        _ database: any Database,
        _ alias: KeepTalkingSharedAlias,
        from nodeID: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws -> Bool {
        let target = KeepTalkingMappingTarget.node(nodeID)
        let existing = try await queryMappings(
            for: target,
            scopeContextID: alias.contextID,
            includeDeleted: true
        )(database)
        .filter(\.$kind, .equal, .alias)
        .all()
        let live = existing.first { $0.deletedAt == nil }

        if let current = live?.suggestion?.alias {
            guard alias.revision > current.revision, !current.hasSameContent(as: alias) else {
                return false
            }
        }

        var released = Set<String>()
        if alias.isEmpty {
            guard let live, let current = live.suggestion else { return false }
            released = current.alias.appearance?.blobIDs ?? []
            live.suggestion = nil
            if live.isVacant {
                released.formUnion(try await softDeleteMappings([live])(database))
            } else {
                try await live.save(on: database)
            }
        } else {
            let row = revivedOrNewAliasRow(
                live: live,
                existing: existing,
                target: target,
                scopeContextID: alias.contextID
            )
            released = (row.suggestion?.alias.appearance?.blobIDs ?? [])
                .subtracting(alias.appearance?.blobIDs ?? [])
            let global = try await queryMappings(for: target)(database)
                .filter(\.$kind, .equal, .alias)
                .first()
            let matchesOwn = [row, global].compactMap { $0 }.contains { Self.isAdopted(alias, by: $0) }
            row.suggestion = KeepTalkingAliasSuggestion(
                alias: alias,
                reviewedRevision: matchesOwn ? alias.revision : nil
            )
            try await row.save(on: database)
        }
        try await pruneReleasedBlobs(released, blobStore: blobStore)(database)
        if !alias.isEmpty, try await isOwnDevice(database, nodeID) {
            try await acceptAliasSuggestion(
                for: target,
                scopeContextID: alias.contextID,
                blobStore: blobStore
            )(database)
        }
        return true
    }

    @KeepTalkingOperation(.public)
    private static func dropGlobalAliasSuggestion(
        _ database: any Database,
        from nodeID: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        guard
            let row = try await suggestionRow(
                database,
                for: .node(nodeID),
                scopeContextID: nil
            ),
            let suggestion = row.suggestion
        else { return }
        var released = suggestion.alias.appearance?.blobIDs ?? []
        row.suggestion = nil
        if row.isVacant {
            released.formUnion(try await softDeleteMappings([row])(database))
        } else {
            try await row.save(on: database)
        }
        try await pruneReleasedBlobs(released, blobStore: blobStore)(database)
    }

    private static func isOwnDevice(_ database: any Database, _ nodeID: UUID) async throws -> Bool {
        try await KeepTalkingNodeRelation.query(on: database)
            .group(.or) { group in
                group.filter(\.$to.$id == nodeID)
                group.filter(\.$from.$id == nodeID)
            }
            .all()
            .contains { $0.relationship == .owner }
    }

    @KeepTalkingOperation(.public)
    private static func pendingAliasSuggestions(
        _ database: any Database,
        scopeContextID: UUID?
    ) async throws -> [KeepTalkingPendingAliasSuggestion] {
        return try await KeepTalkingMapping.query(on: database)
            .filter(\.$kind, .equal, .alias)
            .filter(\.$scopeContext.$id == scopeContextID)
            .filter(\.$deletedAt == nil)
            .filter(\.$suggestion != nil)
            .all()
            .compactMap { row in
                guard let target = row.target, let suggestion = row.suggestion, suggestion.isPending
                else { return nil }
                return KeepTalkingPendingAliasSuggestion(target: target, alias: suggestion.alias)
            }
    }

    @KeepTalkingOperation(.public)
    private static func acceptAliasSuggestion(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID?,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        guard
            let alias = try await suggestionRow(
                database,
                for: target,
                scopeContextID: scopeContextID
            )?
            .suggestion?.alias
        else { return }
        if let name = alias.name {
            try await setAlias(
                name,
                for: target,
                scopeContextID: scopeContextID,
                blobStore: blobStore
            )(database)
        }
        if let appearance = alias.appearance {
            try await setAppearance(
                appearance,
                for: target,
                scopeContextID: scopeContextID,
                blobStore: blobStore
            )(database)
        }
        try await markSuggestionReviewed(database, for: target, scopeContextID: scopeContextID)
    }

    @KeepTalkingOperation(.public)
    private static func ignoreAliasSuggestion(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID?
    ) async throws {
        try await markSuggestionReviewed(database, for: target, scopeContextID: scopeContextID)
    }

    @KeepTalkingOperation(.public)
    private static func acceptAllAliasSuggestions(
        _ database: any Database,
        scopeContextID: UUID?,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        for pending in try await pendingAliasSuggestions(
            scopeContextID: scopeContextID
        )(database) {
            try await acceptAliasSuggestion(
                for: pending.target,
                scopeContextID: scopeContextID,
                blobStore: blobStore
            )(database)
        }
    }

    @KeepTalkingOperation(.public)
    private static func ignoreAllAliasSuggestions(
        _ database: any Database,
        scopeContextID: UUID?
    ) async throws {
        for pending in try await pendingAliasSuggestions(
            scopeContextID: scopeContextID
        )(database) {
            try await ignoreAliasSuggestion(
                for: pending.target,
                scopeContextID: scopeContextID
            )(database)
        }
    }

    // MARK: - Helpers

    private static func markSuggestionReviewed(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID?
    ) async throws {
        guard
            let row = try await suggestionRow(
                database,
                for: target,
                scopeContextID: scopeContextID
            ),
            var suggestion = row.suggestion, suggestion.isPending
        else { return }
        suggestion.reviewedRevision = suggestion.alias.revision
        row.suggestion = suggestion
        try await row.save(on: database)
    }

    private static func suggestionRow(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID?
    ) async throws -> KeepTalkingMapping? {
        try await queryMappings(for: target, scopeContextID: scopeContextID)(database)
            .filter(\.$kind, .equal, .alias)
            .filter(\.$suggestion != nil)
            .first()
    }

    private static func isAdopted(_ alias: KeepTalkingSharedAlias, by own: KeepTalkingMapping) -> Bool {
        let nameMatches =
            alias.name.map { KeepTalkingMapping.normalizeLookupValue($0) == own.normalizedValue }
            ?? true
        let appearanceMatches = alias.appearance.map { $0 == own.appearance } ?? true
        return nameMatches && appearanceMatches
    }

    private static func revivedOrNewAliasRow(
        live: KeepTalkingMapping?,
        existing: [KeepTalkingMapping],
        target: KeepTalkingMappingTarget,
        scopeContextID: UUID?
    ) -> KeepTalkingMapping {
        if let live { return live }
        if let deleted = existing.first {
            deleted.value = ""
            deleted.normalizedValue = ""
            deleted.deletedAt = nil
            return deleted
        }
        return KeepTalkingMapping(target: target, scopeContext: scopeContextID, kind: .alias, value: "")
    }
}
