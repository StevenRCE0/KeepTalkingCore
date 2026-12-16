import FluentKit
import Foundation

/// Live collaborative workspaces, stages, deltas, viewports, resources, and AI workspace tools.
public enum KeepTalkingWorkspaceActuator {
    // MARK: - Lifted state

    @KeepTalkingOperation(.public)
    private static func recordWorkspaceLift(
        _ kt: KeepTalkingClientContext,
        manifest: KeepTalkingWorkspaceManifest,
        snapshot: KeepTalkingWorkspaceSnapshot
    ) {
        kt.workspaceStore.recordLift(manifest: manifest, snapshot: snapshot)
    }

    @KeepTalkingOperation(.public)
    private static func forgetWorkspaceLift(
        _ kt: KeepTalkingClientContext,
        schema: String
    ) {
        kt.workspaceStore.forgetLift(schema: schema)
    }

    @KeepTalkingOperation
    private static func workspaceSections(
        _ kt: KeepTalkingClientContext,
        policy: KeepTalkingWorkspacePromptPolicy = .default
    ) async -> [KeepTalkingWorkspaceSection] {
        let (providers, cached) = kt.workspaceStore.providersAndUncachedLifts()
        guard !providers.isEmpty || !cached.isEmpty else { return [] }
        let budget = policy.perProviderBudget(providerCount: providers.count + cached.count)

        var sections: [KeepTalkingWorkspaceSection] = []

        for provider in providers {
            let manifest = provider.manifest
            var chosen: KeepTalkingWorkspaceSnapshot?
            for granularity in manifest.granularities.sorted(by: >) {
                guard let snapshot = try? await provider.snapshot(granularity: granularity) else {
                    continue
                }
                chosen = snapshot
                if AIMessage.approximateTokens(snapshot.liftedText) <= budget { break }
            }
            guard let chosen else {
                kt.onLog?("[workspace] \(manifest.title) (\(manifest.schema)) gave no snapshot this turn")
                continue
            }
            sections.append(KeepTalkingWorkspaceSection(manifest: manifest, snapshot: chosen))
        }

        sections += cached.values.sorted { $0.manifest.schema < $1.manifest.schema }

        return sections
    }

    // MARK: - Deltas

    @KeepTalkingOperation(.public)
    private static func publishWorkspaceDelta(
        _ kt: KeepTalkingClientContext,
        schema: String,
        change: Data
    ) {
        try? KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingWorkspaceDeltaPayload(
                from: kt.config.node,
                contextID: kt.config.contextID,
                schema: schema,
                change: change
            )
        )(kt)
    }

    @KeepTalkingOperation
    private static func handleIncomingWorkspaceDelta(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingWorkspaceDeltaPayload
    ) -> Bool {
        guard payload.from != kt.config.node, payload.contextID == kt.config.contextID else {
            return false
        }
        kt.signals.workspaceChanges.send(
            KeepTalkingWorkspaceChange(
                contextID: payload.contextID,
                schema: payload.schema,
                origin: payload.from,
                change: payload.change
            )
        )

        return true
    }

    // MARK: - Stages

    @KeepTalkingOperation(.public)
    private static func workspaceStage(
        _ kt: KeepTalkingClientContext,
        schema: String
    ) async throws -> KeepTalkingWorkspaceStage? {
        try await stageRow(kt, schema: schema, holder: kt.config.node)?.stage
    }

    @KeepTalkingOperation(.public)
    private static func workspaceStageData(
        _ kt: KeepTalkingClientContext,
        schema: String
    ) async throws -> KeepTalkingWorkspacePendingStage? {
        guard let stage = try await workspaceStage(schema: schema)(kt) else { return nil }
        guard let data = try await blobData(kt, stage.blobID) else { return nil }

        return KeepTalkingWorkspacePendingStage(stage: stage, data: data)
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func recordWorkspaceStage(
        _ kt: KeepTalkingClientContext,
        schema: String,
        export: KeepTalkingWorkspaceExport
    ) async throws -> KeepTalkingWorkspaceStage {
        let blobID = try await KeepTalkingTransferActuator.storeBlob(
            export.data,
            mimeType: export.mimeType,
            pathExtension: export.pathExtension
        )(kt)
        let stage = KeepTalkingWorkspaceStage(
            schema: schema,
            holder: kt.config.node,
            blobID: blobID,
            mimeType: export.mimeType
        )
        let previous = try await upsertStage(kt, stage)
        if let previous, previous != blobID {
            _ = try? await KeepTalkingTransferActuator.pruneStrayBlobs(
                among: [previous],
                blobStore: kt.blobStore
            )(kt.database)
        }
        announceStage(kt, stage)

        return stage
    }

    @KeepTalkingOperation(.public)
    private static func pendingWorkspaceStages(
        _ kt: KeepTalkingClientContext,
        schema: String
    ) async throws -> [KeepTalkingWorkspacePendingStage] {
        let own = try await workspaceStage(schema: schema)(kt)?.blobID
        var pending: [KeepTalkingWorkspacePendingStage] = []
        var missing: [String] = []
        var seen = Set([own].compactMap(\.self))
        for row in try await stageRows(kt, schema: schema)
        where row.holder != kt.config.node && seen.insert(row.blobID).inserted {
            guard let data = try? await blobData(kt, row.blobID) else {
                missing.append(row.blobID)
                continue
            }
            pending.append(KeepTalkingWorkspacePendingStage(stage: row.stage, data: data))
        }
        await KeepTalkingTransferActuator.requestBlobsIfMissing(missing, in: kt.config.contextID)(kt)

        return pending
    }

    @KeepTalkingOperation
    private static func handleIncomingWorkspaceStage(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingWorkspaceStagePayload
    ) async throws -> Bool {
        guard payload.from != kt.config.node,
            payload.contextID == kt.config.contextID,
            payload.stage.holder != kt.config.node
        else { return false }
        let stage = payload.stage
        // A re-announced stage can decode a hair later than the stored copy (SQLite keeps 1970 seconds, the
        // wire reference-date seconds), so the same blob is never news.
        if let existing = try await stageRow(
            kt,
            schema: stage.schema,
            holder: stage.holder
        ),
            existing.updatedAt >= stage.updatedAt || existing.blobID == stage.blobID
        {
            await KeepTalkingTransferActuator.requestBlobsIfMissing(
                [existing.blobID],
                in: kt.config.contextID
            )(kt)

            return false
        }
        try await upsertStage(kt, stage)
        let own = try await workspaceStage(schema: stage.schema)(kt)?.blobID
        if stage.blobID == own { return true }
        if let data = try await blobData(kt, stage.blobID) {
            kt.signals.workspaceStages.send(
                KeepTalkingWorkspacePendingStage(stage: stage, data: data)
            )
        } else {
            try? await KeepTalkingTransferActuator.announceWantedBlobs(
                [stage.blobID],
                in: kt.config.contextID
            )(kt)
        }

        return true
    }

    @KeepTalkingOperation
    private static func offerStagesIfArrived(
        _ kt: KeepTalkingClientContext,
        blobID: String
    ) async {
        guard
            let rows = try? await KeepTalkingWorkspaceStageRow.query(on: kt.localStore.database)
                .filter(\.$context.$id == kt.config.contextID)
                .filter(\.$blobID == blobID)
                .all()
        else { return }
        for row in rows where row.holder != kt.config.node {
            let own = try? await workspaceStage(schema: row.workspaceSchema)(kt)?.blobID
            guard own != blobID, let data = try? await blobData(kt, blobID) else {
                continue
            }
            kt.signals.workspaceStages.send(
                KeepTalkingWorkspacePendingStage(stage: row.stage, data: data)
            )
        }
    }

    @KeepTalkingOperation
    private static func broadcastWorkspaceStages(_ kt: KeepTalkingClientContext) async {
        await publishWorkspaceCatalog()(kt)
        await publishWorkspaceResources()(kt)
        await reconcileWorkspaceStages()(kt)
        await passOnHeldStages(kt)
    }

    @KeepTalkingOperation
    private static func reconcileWorkspaceStages(_ kt: KeepTalkingClientContext) async {
        guard let rows = try? await stageRows(kt) else { return }
        for row in rows where row.holder == kt.config.node {
            announceStage(kt, row.stage)
        }
        await KeepTalkingTransferActuator.requestBlobsIfMissing(
            rows.filter { $0.holder != kt.config.node }.map(\.blobID),
            in: kt.config.contextID
        )(kt)
    }

    private static func passOnHeldStages(_ kt: KeepTalkingClientContext) async {
        guard let rows = try? await stageRows(kt) else { return }
        let online = kt.client.onlineNodeIDs()
        var announced = Set(
            rows.filter { $0.holder == kt.config.node }.map { [$0.workspaceSchema, $0.blobID] }
        )
        for row in rows where !online.contains(row.holder) {
            guard !announced.contains([row.workspaceSchema, row.blobID]),
                (try? await KeepTalkingTransferActuator.isBlobReady(blobID: row.blobID)(kt)) == true
            else { continue }
            announced.insert([row.workspaceSchema, row.blobID])
            announceStage(kt, row.stage)
        }
    }

    private static func announceStage(_ kt: KeepTalkingClientContext, _ stage: KeepTalkingWorkspaceStage) {
        try? KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingWorkspaceStagePayload(
                from: kt.config.node,
                contextID: kt.config.contextID,
                stage: stage
            )
        )(kt)
    }

    @discardableResult
    private static func upsertStage(
        _ kt: KeepTalkingClientContext,
        _ stage: KeepTalkingWorkspaceStage
    ) async throws -> String? {
        let contextID = kt.config.contextID
        return try await kt.localStore.database.transaction { db -> String? in
            let row = try await KeepTalkingWorkspaceStageRow.query(on: db)
                .filter(\.$context.$id == contextID)
                .filter(\.$workspaceSchema == stage.schema)
                .filter(\.$holder == stage.holder)
                .first()
            let previous = row?.blobID
            if let row {
                row.adopt(stage)
                try await row.save(on: db)
            } else {
                try await KeepTalkingWorkspaceStageRow(contextID: contextID, stage: stage)
                    .save(on: db)
            }
            return previous
        }
    }

    private static func stageRow(
        _ kt: KeepTalkingClientContext,
        schema: String,
        holder: UUID
    ) async throws -> KeepTalkingWorkspaceStageRow? {
        try await KeepTalkingWorkspaceStageRow.query(on: kt.localStore.database)
            .filter(\.$context.$id == kt.config.contextID)
            .filter(\.$workspaceSchema == schema)
            .filter(\.$holder == holder)
            .first()
    }

    private static func stageRows(
        _ kt: KeepTalkingClientContext,
        schema: String? = nil
    ) async throws -> [KeepTalkingWorkspaceStageRow] {
        var query = KeepTalkingWorkspaceStageRow.query(on: kt.localStore.database)
            .filter(\.$context.$id == kt.config.contextID)
        if let schema { query = query.filter(\.$workspaceSchema == schema) }
        return try await query.all()
    }

    private static func blobData(
        _ kt: KeepTalkingClientContext,
        _ blobID: String
    ) async throws -> Data? {
        guard let record = try await KeepTalkingTransferActuator.blobRecord(for: blobID)(kt),
            record.availability == .ready
        else { return nil }
        return try kt.blobStore.read(relativePath: record.relativePath, blobID: blobID)
    }

    @KeepTalkingOperation
    private static func handleIncomingWorkspaceViewport(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingWorkspaceViewportPayload
    ) {
        guard payload.from != kt.config.node, payload.contextID == kt.config.contextID else {
            return
        }
        guard case .following(let leader) = kt.signals.workspaceFollowMode.current,
            leader == payload.from
        else { return }
        kt.signals.workspaceViewports.send(
            KeepTalkingWorkspaceViewportUpdate(
                contextID: payload.contextID,
                schema: payload.schema,
                from: payload.from,
                state: payload.state
            )
        )
    }

    // MARK: - Context workspaces

    @KeepTalkingOperation(.public)
    private static func contextWorkspaces(_ kt: KeepTalkingClientContext) async throws
        -> [KeepTalkingContextWorkspaceRecord]
    {
        try await allContextWorkspaceRecords()(kt).filter { !$0.isRemoved }
    }

    @KeepTalkingOperation
    private static func allContextWorkspaceRecords(_ kt: KeepTalkingClientContext) async throws
        -> [KeepTalkingContextWorkspaceRecord]
    {
        let contextID = kt.config.contextID

        return try await kt.localStore.database.transaction { db in
            try await KeepTalkingContextWorkspace.query(on: db)
                .filter(\.$context.$id == contextID)
                .all()
                .map(\.record)
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func addContextWorkspace(
        _ kt: KeepTalkingClientContext,
        schema: String,
        title: String,
        kind: KeepTalkingWorkspaceKind,
        provider: String
    ) async throws -> KeepTalkingContextWorkspaceRecord {
        let record = KeepTalkingContextWorkspaceRecord(
            schema: schema,
            title: title,
            kind: kind,
            provider: provider,
            addedBy: kt.config.node
        )
        try await mergeContextWorkspaces([record])(kt)
        await publishWorkspaceCatalog()(kt)

        return record
    }

    @KeepTalkingOperation(.public)
    private static func renameContextWorkspace(
        _ kt: KeepTalkingClientContext,
        schema: String,
        title: String
    ) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            var record = try await allContextWorkspaceRecords()(kt).first(where: {
                $0.schema == schema && !$0.isRemoved
            })
        else { return }
        record.title = trimmed
        record.updatedAt = Date()
        try await mergeContextWorkspaces([record])(kt)
        await publishWorkspaceCatalog()(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeContextWorkspace(
        _ kt: KeepTalkingClientContext,
        schema: String
    ) async throws {
        guard
            var record = try await allContextWorkspaceRecords()(kt).first(where: {
                $0.schema == schema
            })
        else { return }
        record.isRemoved = true
        record.updatedAt = Date()
        try await mergeContextWorkspaces([record])(kt)
        await publishWorkspaceCatalog()(kt)
    }

    @discardableResult
    @KeepTalkingOperation
    private static func mergeContextWorkspaces(
        _ kt: KeepTalkingClientContext,
        _ incoming: [KeepTalkingContextWorkspaceRecord]
    ) async throws -> Bool {
        let contextID = kt.config.contextID
        let changed = try await kt.localStore.database.transaction { db -> Bool in
            let existing = try await KeepTalkingContextWorkspace.query(on: db)
                .filter(\.$context.$id == contextID)
                .all()
            var bySchema = Dictionary(
                existing.map { ($0.workspaceSchema, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var changed = false
            for record in incoming {
                if let row = bySchema[record.schema] {
                    guard record.updatedAt > row.updatedAt else { continue }
                    row.adopt(record)
                    try await row.save(on: db)
                } else {
                    let row = KeepTalkingContextWorkspace(contextID: contextID, record: record)
                    try await row.save(on: db)
                    bySchema[record.schema] = row
                }
                changed = true
            }

            return changed
        }
        if changed { kt.signals.workspaceCatalogChanges.send(contextID) }

        return changed
    }

    @KeepTalkingOperation
    private static func handleIncomingWorkspaceCatalog(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingWorkspaceCatalogPayload
    ) async throws -> Bool {
        guard payload.from != kt.config.node, payload.contextID == kt.config.contextID else {
            return false
        }

        return try await mergeContextWorkspaces(payload.workspaces)(kt)
    }

    @KeepTalkingOperation
    private static func publishWorkspaceCatalog(_ kt: KeepTalkingClientContext) async {
        guard let records = try? await allContextWorkspaceRecords()(kt), !records.isEmpty
        else { return }
        try? KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingWorkspaceCatalogPayload(
                from: kt.config.node,
                contextID: kt.config.contextID,
                workspaces: records
            )
        )(kt)
    }

    // MARK: - Viewport

    @KeepTalkingOperation(.public)
    private static func setWorkspaceFollowMode(
        _ kt: KeepTalkingClientContext,
        _ mode: KeepTalkingWorkspaceFollowMode
    ) {
        kt.signals.workspaceFollowMode.send(ifChanged: mode)
    }

    @KeepTalkingOperation(.public)
    private static func publishWorkspaceViewport(
        _ kt: KeepTalkingClientContext,
        schema: String,
        _ state: KeepTalkingWorkspaceViewport
    ) {
        guard kt.signals.workspaceFollowMode.current == .broadcasting else { return }
        try? KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingWorkspaceViewportPayload(
                from: kt.config.node,
                contextID: kt.config.contextID,
                schema: schema,
                state: state
            )
        )(kt)
    }

    // MARK: - Tools & Resources
}
