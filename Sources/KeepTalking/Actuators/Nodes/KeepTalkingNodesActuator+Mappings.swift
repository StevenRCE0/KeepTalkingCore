import FluentKit
import Foundation

/// Mapping storage surface for aliases, appearances, tags, and suggestion review.
extension KeepTalkingNodesActuator {
    public static func aliasLookup(mappings: [KeepTalkingMapping])
        -> KeepTalkingAliasLookup
    {
        KeepTalkingAliasLookup(mappings: mappings)
    }

    @KeepTalkingOperation(.public)
    private static func aliasLookup(_ database: any Database) async throws
        -> KeepTalkingAliasLookup
    {
        return KeepTalkingAliasLookup(
            mappings: try await KeepTalkingMapping.query(on: database).all()
        )
    }

    @KeepTalkingOperation(.public)
    private static func mappings(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID? = nil,
        includeDeleted: Bool = false
    ) async throws -> [KeepTalkingMapping] {
        return try await queryMappings(
            for: target,
            scopeContextID: scopeContextID,
            includeDeleted: includeDeleted
        )(database)
        .sort(\.$value, .ascending)
        .all()
    }

    @KeepTalkingOperation(.public)
    private static func alias(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID? = nil
    ) async throws -> String? {
        return try await queryMappings(
            for: target,
            scopeContextID: scopeContextID
        )(database)
        .filter(\.$kind, .equal, .alias)
        .first()
        // A nameless row (appearance only) is no alias.
        .flatMap { KeepTalkingMapping.normalizeOptional($0.value) }
    }

    @KeepTalkingOperation(.public)
    private static func tags(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        namespace: String? = nil
    ) async throws -> [KeepTalkingMapping] {
        return try await queryMappings(
            for: target
        )(database)
        .filter(\.$kind, .equal, .tag)
        .filter(\.$namespace == KeepTalkingMapping.normalizeOptional(namespace))
        .sort(\.$value, .ascending)
        .all()
    }

    /// Names `target`. A nil or blank alias removes the name — but a row that
    /// still holds something else (an appearance, a suggestion, sharing)
    /// stays, nameless.
    @KeepTalkingOperation(.public)
    private static func setAlias(
        _ database: any Database,
        _ alias: String?,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID? = nil,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        let value = KeepTalkingMapping.normalizeStoredValue(alias ?? "")
        let existing = try await queryMappings(
            for: target,
            scopeContextID: scopeContextID,
            includeDeleted: true
        )(database)
        .filter(\.$kind, .equal, .alias)
        .all()
        let live = existing.filter { $0.deletedAt == nil }

        let released: Set<String>
        if value.isEmpty {
            for row in live {
                row.value = ""
                row.normalizedValue = ""
            }
            let keeper = live.first { !$0.isVacant }
            try await keeper?.save(on: database)
            released = try await softDeleteMappings(
                live.filter { $0 !== keeper }
            )(database)
        } else {
            let primary =
                live.first
                ?? existing.first
                ?? KeepTalkingMapping(
                    target: target,
                    scopeContext: scopeContextID,
                    kind: .alias,
                    value: value
                )
            primary.namespace = nil
            primary.value = value
            primary.normalizedValue = KeepTalkingMapping.normalizeLookupValue(value)
            primary.deletedAt = nil
            try await primary.save(on: database)

            released = try await softDeleteMappings(
                existing.filter { $0 !== primary && $0.deletedAt == nil }
            )(database)
        }
        try await pruneReleasedBlobs(released, blobStore: blobStore)(database)
    }

    // MARK: - Appearance

    /// The appearance on `target`'s alias row in exactly this scope — no
    /// scoped-to-global fallback.
    @KeepTalkingOperation(.public)
    private static func appearance(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID? = nil
    ) async throws -> KeepTalkingMappingAppearance? {
        return try await queryMappings(
            for: target,
            scopeContextID: scopeContextID
        )(database)
        .filter(\.$kind, .equal, .alias)
        .first()?
        .appearance
    }

    /// Sets the appearance on `target`'s alias row, creating a nameless row
    /// when there is no alias yet. Nil or empty clears it, and a row left
    /// holding nothing is removed.
    @KeepTalkingOperation(.public)
    private static func setAppearance(
        _ database: any Database,
        _ appearance: KeepTalkingMappingAppearance?,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID? = nil,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        let appearance = KeepTalkingMapping.normalizeAppearance(appearance)
        let existing = try await queryMappings(
            for: target,
            scopeContextID: scopeContextID,
            includeDeleted: true
        )(database)
        .filter(\.$kind, .equal, .alias)
        .all()
        let live = existing.first { $0.deletedAt == nil }

        var released = Set<String>()
        if let appearance {
            let primary =
                live
                ?? existing.first
                ?? KeepTalkingMapping(
                    target: target,
                    scopeContext: scopeContextID,
                    kind: .alias,
                    value: ""
                )
            if primary.deletedAt != nil {
                // The name was removed when the row was; only the face returns.
                primary.value = ""
                primary.normalizedValue = ""
                primary.deletedAt = nil
            }
            released = (primary.appearance?.blobIDs ?? []).subtracting(appearance.blobIDs)
            primary.appearance = appearance
            try await primary.save(on: database)
        } else if let live, let current = live.appearance {
            released = current.blobIDs
            live.appearance = nil
            if live.isVacant {
                released.formUnion(try await softDeleteMappings([live])(database))
            } else {
                try await live.save(on: database)
            }
        }
        try await pruneReleasedBlobs(released, blobStore: blobStore)(database)
    }

    static func mappingBlobIDs(
        _ query: QueryBuilder<KeepTalkingMapping>
    ) async throws -> Set<String> {
        try await query
            .group(.or) { group in
                group.filter(\.$appearance != nil)
                group.filter(\.$suggestion != nil)
            }
            .all()
            .reduce(into: Set<String>()) { $0.formUnion($1.blobIDs) }
    }

    @KeepTalkingOperation
    private static func pruneReleasedBlobs(
        _ database: any Database,
        _ blobIDs: Set<String>,
        blobStore: KeepTalkingBlobStore?
    ) async throws {
        try await withDatabase(database, lane: .background) { database in
            guard let blobStore, !blobIDs.isEmpty else { return }
            try await KeepTalkingTransferActuator.pruneStrayBlobs(
                among: blobIDs,
                blobStore: blobStore
            )(database)
        }
    }

    @KeepTalkingOperation(.public)
    private static func addTag(
        _ database: any Database,
        _ value: String,
        namespace: String? = nil,
        to target: KeepTalkingMappingTarget
    ) async throws {
        let storedValue = KeepTalkingMapping.normalizeStoredValue(value)
        guard !storedValue.isEmpty else {
            throw KeepTalkingMappingError.emptyValue
        }

        let normalizedNamespace = KeepTalkingMapping.normalizeOptional(namespace)
        let normalizedValue = KeepTalkingMapping.normalizeLookupValue(storedValue)
        let existing = try await queryMappings(
            for: target,
            includeDeleted: true
        )(database)
        .filter(\.$kind, .equal, .tag)
        .filter(\.$namespace == normalizedNamespace)
        .filter(\.$normalizedValue == normalizedValue)
        .first()
        let mapping =
            existing
            ?? KeepTalkingMapping(
                target: target,
                kind: .tag,
                namespace: normalizedNamespace,
                value: storedValue
            )
        mapping.namespace = normalizedNamespace
        if existing == nil || mapping.deletedAt != nil {
            mapping.value = storedValue
            mapping.normalizedValue = normalizedValue
        }
        if mapping.appearance == nil {
            mapping.appearance = try await tagAppearance(
                database,
                namespace: normalizedNamespace,
                normalizedValue: normalizedValue
            )
        }
        mapping.deletedAt = nil
        try await mapping.save(on: database)
    }

    /// Repaints every mapping row that carries the given tag.
    @KeepTalkingOperation(.public)
    private static func setTagAppearance(
        _ database: any Database,
        _ appearance: KeepTalkingMappingAppearance?,
        forTag value: String,
        namespace: String? = nil,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        let normalizedValue = KeepTalkingMapping.normalizeLookupValue(value)
        guard !normalizedValue.isEmpty else {
            return
        }

        let normalizedNamespace = KeepTalkingMapping.normalizeOptional(namespace)
        let appearance = KeepTalkingMapping.normalizeAppearance(appearance)
        let mappings = try await KeepTalkingMapping.query(on: database)
            .filter(\.$kind, .equal, .tag)
            .filter(\.$namespace == normalizedNamespace)
            .filter(\.$normalizedValue == normalizedValue)
            .all()

        var released = Set<String>()
        for mapping in mappings where mapping.appearance != appearance {
            released.formUnion(mapping.appearance?.blobIDs ?? [])
            mapping.appearance = appearance
            try await mapping.save(on: database)
        }
        released.subtract(appearance?.blobIDs ?? [])
        try await pruneReleasedBlobs(released, blobStore: blobStore)(database)
    }

    @KeepTalkingOperation(.public)
    private static func removeTag(
        _ database: any Database,
        _ value: String,
        namespace: String? = nil,
        from target: KeepTalkingMappingTarget
    ) async throws {
        let normalizedValue = KeepTalkingMapping.normalizeLookupValue(value)
        guard !normalizedValue.isEmpty else {
            return
        }

        let normalizedNamespace = KeepTalkingMapping.normalizeOptional(namespace)
        let existing = try await queryMappings(for: target)(database)
            .filter(\.$kind, .equal, .tag)
            .filter(\.$namespace == normalizedNamespace)
            .filter(\.$normalizedValue == normalizedValue)
            .all()

        try await softDeleteMappings(existing)(database)
    }

    @KeepTalkingOperation
    private static func queryMappings(
        _ database: any Database,
        for target: KeepTalkingMappingTarget,
        scopeContextID: UUID? = nil,
        includeDeleted: Bool = false
    ) -> QueryBuilder<KeepTalkingMapping> {
        let query = KeepTalkingMapping.query(on: database)
            .filter(\.$scopeContext.$id == scopeContextID)
        let scopedQuery =
            switch target {
                case .node(let node):
                    query
                        .filter(\.$node.$id == node)
                        .filter(\.$context.$id == nil)
                        .filter(\.$thread == nil)
                        .filter(\.$action.$id == nil)
                case .context(let context):
                    query
                        .filter(\.$context.$id == context)
                        .filter(\.$node.$id == nil)
                        .filter(\.$thread == nil)
                        .filter(\.$action.$id == nil)
                case .thread(let thread):
                    query
                        .filter(\.$thread == thread)
                        .filter(\.$node.$id == nil)
                        .filter(\.$context.$id == nil)
                        .filter(\.$action.$id == nil)
                case .action(let action):
                    query
                        .filter(\.$action.$id == action)
                        .filter(\.$node.$id == nil)
                        .filter(\.$context.$id == nil)
                        .filter(\.$thread == nil)
            }

        guard !includeDeleted else {
            return scopedQuery
        }

        return scopedQuery.filter(\.$deletedAt == nil)
    }

    @discardableResult
    @KeepTalkingOperation
    private static func softDeleteMappings(
        _ database: any Database,
        _ mappings: [KeepTalkingMapping]
    ) async throws -> Set<String> {
        guard !mappings.isEmpty else {
            return []
        }

        let deletedAt = Date()
        var released = Set<String>()
        for mapping in mappings {
            if mapping.kind == .alias {
                released.formUnion(mapping.blobIDs)
                mapping.appearance = nil
                mapping.suggestion = nil
            }
            mapping.deletedAt = deletedAt
            try await mapping.save(on: database)
        }
        return released
    }

    private static func tagAppearance(
        _ database: any Database,
        namespace: String?,
        normalizedValue: String
    ) async throws -> KeepTalkingMappingAppearance {
        try await KeepTalkingMapping.query(on: database)
            .filter(\.$kind, .equal, .tag)
            .filter(\.$namespace == namespace)
            .filter(\.$normalizedValue == normalizedValue)
            .filter(\.$appearance != nil)
            .sort(\.$createdAt, .ascending)
            .first()?
            .appearance
            ?? KeepTalkingMappingAppearance(color: [.init(KeepTalkingMapping.randomColorHex())])
    }
}
