import FluentKit
import Foundation

extension KeepTalkingWorkspaceActuator {
    @KeepTalkingOperation
    private static func workspaceTools(_ kt: KeepTalkingClientContext) -> [KeepTalkingActionToolDefinition] {
        let (live, cachedManifests) = kt.workspaceStore.manifestsAndCached()
        let known = live + cachedManifests
        guard !known.isEmpty else { return [] }
        var tools = [KeepTalkingOrchestrationActuator.makeWorkspaceSnapshotTool(manifests: known)]
        let writable = live.filter { !$0.mutations.isEmpty }
        if !writable.isEmpty {
            tools.append(KeepTalkingOrchestrationActuator.makeWorkspaceMutateTool(manifests: writable))
        }

        return tools
    }

    private static func workspaceProvider(
        _ kt: KeepTalkingClientContext,
        schema: String?
    ) -> (any KeepTalkingWorkspaceProviding)? {
        kt.workspaceStore.provider(schema: schema)
    }

    @KeepTalkingOperation(.public)
    private static func workspaceResources(
        _ kt: KeepTalkingClientContext,
        schema: String
    ) async throws -> [KeepTalkingWorkspaceResourceRecord] {
        try await allWorkspaceResourceRecords()(kt).filter {
            $0.schema == schema && !$0.isRemoved
        }
    }

    @KeepTalkingOperation
    private static func allWorkspaceResourceRecords(_ kt: KeepTalkingClientContext) async throws
        -> [KeepTalkingWorkspaceResourceRecord]
    {
        let contextID = kt.config.contextID

        return try await kt.localStore.database.transaction { db in
            try await KeepTalkingWorkspaceResourceRow.query(on: db)
                .filter(\.$context.$id == contextID)
                .all()
                .map(\.record)
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func claimWorkspaceResource(
        _ kt: KeepTalkingClientContext,
        schema: String,
        attachmentID: UUID
    ) async throws -> KeepTalkingWorkspaceResourceRecord {
        let existing = try await allWorkspaceResourceRecords()(kt).first {
            $0.schema == schema && $0.resourceID == attachmentID
        }

        if let existing, !existing.isRemoved { return existing }

        guard
            let attachment = try await KeepTalkingOrchestrationActuator.contextAttachment(
                attachmentID,
                in: kt.config.contextID
            )(kt.database)
        else {
            throw KeepTalkingWorkspaceError.resourceNotFound(attachmentID.uuidString.lowercased())
        }

        let record = KeepTalkingWorkspaceResourceRecord(
            schema: schema,
            resourceID: attachmentID,
            blobID: attachment.blobID,
            mimeType: attachment.mimeType,
            filename: attachment.filename,
            addedBy: kt.config.node
        )

        try await mergeWorkspaceResources([record])(kt)
        await publishWorkspaceResources()(kt)

        return record
    }

    @KeepTalkingOperation(.public)
    private static func releaseWorkspaceResources(
        _ kt: KeepTalkingClientContext,
        schema: String,
        keeping: Set<UUID>
    ) async throws {
        let now = Date()
        let released = try await workspaceResources(schema: schema)(kt)
            .filter { !keeping.contains($0.resourceID) }
            .map { record in
                var record = record
                record.isRemoved = true
                record.updatedAt = now

                return record
            }
        guard !released.isEmpty else { return }
        try await mergeWorkspaceResources(released)(kt)
        await publishWorkspaceResources()(kt)
    }

    @discardableResult
    @KeepTalkingOperation
    private static func mergeWorkspaceResources(
        _ kt: KeepTalkingClientContext,
        _ incoming: [KeepTalkingWorkspaceResourceRecord]
    ) async throws -> Bool {
        let contextID = kt.config.contextID
        let stored = try await kt.localStore.database.transaction {
            db -> [KeepTalkingWorkspaceResourceRecord] in
            let existing = try await KeepTalkingWorkspaceResourceRow.query(on: db)
                .filter(\.$context.$id == contextID)
                .all()
            var byKey = Dictionary(
                existing.map { ("\($0.workspaceSchema)/\($0.resourceID)", $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var stored: [KeepTalkingWorkspaceResourceRecord] = []
            for record in incoming {
                let key = "\(record.schema)/\(record.resourceID)"
                if let row = byKey[key] {
                    guard record.updatedAt > row.updatedAt else { continue }
                    row.adopt(record)
                    try await row.save(on: db)
                } else {
                    let row = KeepTalkingWorkspaceResourceRow(contextID: contextID, record: record)
                    try await row.save(on: db)
                    byKey[key] = row
                }
                stored.append(record)
            }

            return stored
        }
        await KeepTalkingTransferActuator.requestBlobsIfMissing(
            stored.filter { !$0.isRemoved }.map(\.blobID),
            in: contextID
        )(kt)

        return !stored.isEmpty
    }

    @KeepTalkingOperation
    private static func handleIncomingWorkspaceResources(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingWorkspaceResourcesPayload
    ) async throws -> Bool {
        guard payload.from != kt.config.node, payload.contextID == kt.config.contextID else {
            return false
        }

        return try await mergeWorkspaceResources(payload.resources)(kt)
    }

    @KeepTalkingOperation
    private static func publishWorkspaceResources(_ kt: KeepTalkingClientContext) async {
        guard let records = try? await allWorkspaceResourceRecords()(kt), !records.isEmpty
        else { return }
        try? KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingWorkspaceResourcesPayload(
                from: kt.config.node,
                contextID: kt.config.contextID,
                resources: records
            )
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func workspaceResource(
        _ kt: KeepTalkingClientContext,
        _ id: UUID
    ) async throws -> KeepTalkingWorkspaceResource {
        let handle = id.uuidString.lowercased()
        let source: (blobID: String, mimeType: String, name: String)
        if let held = try await allWorkspaceResourceRecords()(kt).first(where: {
            $0.resourceID == id && !$0.isRemoved
        }) {
            source = (held.blobID, held.mimeType, held.filename)
        } else if let attachment = try await KeepTalkingOrchestrationActuator.contextAttachment(
            id,
            in: kt.config.contextID
        )(kt.database) {
            source = (attachment.blobID, attachment.mimeType, attachment.filename)
        } else {
            throw KeepTalkingWorkspaceError.resourceNotFound(handle)
        }
        guard source.mimeType.hasPrefix("image/") else {
            throw KeepTalkingWorkspaceError.resourceUnsupported(handle, mimeType: source.mimeType)
        }
        let record = try await KeepTalkingBlobRecord.query(on: kt.localStore.database)
            .filter(\.$id, .equal, source.blobID)
            .first()
        guard let record, record.availability == .ready else {
            try? await KeepTalkingTransferActuator.announceWantedBlobs(
                [source.blobID],
                in: kt.config.contextID
            )(kt)
            throw KeepTalkingWorkspaceError.resourceNotReady(handle)
        }
        let data = try kt.blobStore.read(relativePath: record.relativePath, blobID: source.blobID)
        guard
            let fitted = KeepTalkingImageDownscaler.fitted(
                data,
                mimeType: source.mimeType,
                target: KeepTalkingWorkspaceResource.imageTarget
            )
        else {
            throw KeepTalkingWorkspaceError.resourceUnsupported(handle, mimeType: source.mimeType)
        }
        record.lastAccessedAt = Date()
        try? await record.save(on: kt.localStore.database)

        return KeepTalkingWorkspaceResource(
            id: id,
            name: source.name,
            mimeType: fitted.mimeType,
            dataURL: "data:\(fitted.mimeType);base64,\(fitted.data.base64EncodedString())"
        )
    }

    private static func inlineWorkspaceResource(
        _ kt: KeepTalkingClientContext,
        in payload: Any,
        schema: String
    ) async throws -> Any {
        guard var object = payload as? [String: Any], let raw = object["resourceHandle"] as? String else {
            return payload
        }
        let handleText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let id = await KeepTalkingIOManager(client: kt.client)
                .resolveResourceHandle(handleText, contextID: kt.config.contextID).settledID
        else { throw KeepTalkingWorkspaceError.resourceNotFound(handleText) }
        let resource = try await workspaceResource(id)(kt)
        try await claimWorkspaceResource(schema: schema, attachmentID: id)(kt)
        object["resource"] = resource.jsonObject
        object.removeValue(forKey: "resourceHandle")

        return object
    }

    @KeepTalkingOperation
    private static func executeWorkspaceSnapshotToolCall(
        _ kt: KeepTalkingClientContext,
        rawArguments: String
    ) async -> String {
        let args = (try? KeepTalkingOrchestrationActuator.decodeToolArguments(rawArguments)) ?? [:]
        let schema = args["schema"]?.stringValue
        let granularity =
            KeepTalkingWorkspaceGranularity(rawValue: args["granularity"]?.stringValue ?? "") ?? .full
        guard let provider = workspaceProvider(kt, schema: schema) else {
            if let schema,
                let cached = kt.workspaceStore.cachedLift(schema: schema)
            {
                return workspaceSnapshotPayload(
                    cached.manifest,
                    cached.snapshot,
                    note: "from the last lift; no page is open"
                )
            }

            return toolError(
                KeepTalkingWorkspaceError.noWorkspace(schema: schema).localizedDescription
            )
        }
        do {
            let snapshot = try await provider.snapshot(granularity: granularity)

            return workspaceSnapshotPayload(provider.manifest, snapshot, note: nil)
        } catch {
            return toolError("could not read \(provider.manifest.schema): \(error.localizedDescription)")
        }
    }

    @KeepTalkingOperation
    private static func executeWorkspaceMutateToolCall(
        _ kt: KeepTalkingClientContext,
        rawArguments: String
    ) async -> String {
        guard let data = rawArguments.data(using: .utf8),
            let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawMutations = args["mutations"] as? [[String: Any]]
        else {
            return toolError(
                "expected {\"schema\": string, \"mutations\": [{operation, payload, targetElementID?}]}"
            )
        }
        let schema = args["schema"] as? String
        guard let provider = workspaceProvider(kt, schema: schema) else {
            return toolError(
                KeepTalkingWorkspaceError.noWorkspace(schema: schema).localizedDescription
            )
        }
        var mutations: [KeepTalkingWorkspaceMutation] = []
        var unresolved: [String] = []
        for (index, raw) in rawMutations.enumerated() {
            guard let operation = raw["operation"] as? String else { continue }
            let payload: Any
            do {
                payload = try await inlineWorkspaceResource(
                    kt,
                    in: raw["payload"] ?? [String: Any](),
                    schema: provider.manifest.schema
                )
            } catch {
                unresolved.append("mutation \(index + 1) (\(operation)): \(error.localizedDescription)")
                continue
            }
            guard JSONSerialization.isValidJSONObject(payload),
                let payloadData = try? JSONSerialization.data(withJSONObject: payload)
            else { continue }
            mutations.append(
                KeepTalkingWorkspaceMutation(
                    operation: operation,
                    payloadJSON: String(decoding: payloadData, as: UTF8.self),
                    targetElementID: raw["targetElementID"] as? String
                )
            )
        }
        guard !mutations.isEmpty else {
            return toolError((["no valid mutations"] + unresolved).joined(separator: "; "))
        }
        do {
            let result = try await provider.applyMutations(mutations)
            let failed = result.failed + unresolved.count
            let object: [String: Any] = [
                "ok": failed == 0,
                "schema": provider.manifest.schema,
                "applied": result.applied,
                "failed": failed,
                "createdElementIDs": result.createdElementIDs,
                "errors": result.errors + unresolved,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)

            return String(decoding: data, as: UTF8.self)
        } catch {
            return toolError("could not change \(provider.manifest.schema): \(error.localizedDescription)")
        }
    }

    private static func workspaceSnapshotPayload(
        _ manifest: KeepTalkingWorkspaceManifest,
        _ snapshot: KeepTalkingWorkspaceSnapshot,
        note: String?
    ) -> String {
        var object: [String: Any] = [
            "ok": true,
            "schema": manifest.schema,
            "title": manifest.title,
            "granularity": snapshot.granularity.rawValue,
            "stats": [
                "totalElements": snapshot.stats.totalElements,
                "visibleElements": snapshot.stats.visibleElements,
                "selectedElements": snapshot.stats.selectedElements,
                "groups": snapshot.stats.groups,
                "connections": snapshot.stats.connections,
            ],
            "text": snapshot.liftedText,
        ]
        if let note { object["note"] = note }
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static func toolError(_ message: String) -> String {
        let data =
            (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message]))
            ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
