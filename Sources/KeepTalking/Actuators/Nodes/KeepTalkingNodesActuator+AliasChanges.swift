import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    /// Makes the user's own change to an alias. Returns the transaction to publish to their other devices, or nil when
    /// there is nothing to tell them.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func changeAlias(
        _ database: any Database,
        _ change: KeepTalkingAliasChange,
        by nodeID: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws -> KeepTalkingDirectTransactionDTO? {
        try await database.transaction { db in
            guard let body = change.transaction else {
                try await store(db, change, blobStore: blobStore)
                return nil
            }
            let shared = try await KeepTalkingDirectTransaction.query(on: db)
                .filter(\.$subject == body.subject)
                .first()
            if try await isCurrent(db, change), shared == nil || shared?.body == body { return nil }
            try await store(db, change, blobStore: blobStore)
            return try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(body, by: nodeID)(db)
        }
    }

    /// Takes in a change from another of the user's devices. A person this device hasn't met is added as seen. False
    /// when it doesn't have the conversation yet.
    @KeepTalkingOperation
    private static func applyAliasChange(
        _ database: any Database,
        _ change: KeepTalkingAliasChange,
        to nodeID: UUID,
        blobStore: KeepTalkingBlobStore?
    ) async throws -> Bool {
        if let scope = change.scopeContextID, try await KeepTalkingContext.find(scope, on: database) == nil {
            return false
        }
        switch change.target {
            case .node(let id):
                if !change.isEmpty { try await addSeen(database, id, by: nodeID) }
            case .context(let id):
                guard try await KeepTalkingContext.find(id, on: database) != nil else { return false }
            case .thread, .action:
                return false
        }
        try await store(database, change, blobStore: blobStore)
        try await reviewAdoptedSuggestion(for: change.target, scopeContextID: change.scopeContextID)(database)
        return true
    }

    private static func addSeen(_ database: any Database, _ id: UUID, by nodeID: UUID) async throws {
        guard try await KeepTalkingNode.find(id, on: database) == nil else { return }
        try await KeepTalkingNode.findOrCreate(nodeID, on: database)
        // Only another device has met them, so they must not look online here.
        try await KeepTalkingNode(id: id, lastSeenAt: .distantPast).create(on: database)
        try await KeepTalkingNodeRelation.firstOrCreate(from: nodeID, to: id, initial: .seen, on: database)
    }

    /// Records the aliases that nothing has shared yet, as older than any change.
    @KeepTalkingOperation
    private static func seedAliases(_ database: any Database, by nodeID: UUID) async throws -> Int {
        try await database.transaction { db in
            var shared = Set(try await KeepTalkingDirectTransaction.query(on: db).all(\.$subject))
            let rows = try await KeepTalkingMapping.query(on: db)
                .filter(\.$kind == .alias)
                .filter(\.$deletedAt == nil)
                .all()
            var seeded = 0
            for row in rows {
                guard let target = row.target else { continue }
                let fields: [KeepTalkingAliasChange.Field] = [.name(row.value), .appearance(row.appearance)]
                for field in fields {
                    let change = KeepTalkingAliasChange(field, for: target, scopeContextID: row.$scopeContext.id)
                    guard !change.isEmpty, case .alias? = change.transaction, let body = change.transaction,
                        shared.insert(body.subject).inserted
                    else { continue }
                    try await KeepTalkingDirectTransactionActuator.seedDirectTransaction(body, by: nodeID)(db)
                    seeded += 1
                }
            }
            return seeded
        }
    }

    private static func isCurrent(_ database: any Database, _ change: KeepTalkingAliasChange) async throws -> Bool {
        switch change.field {
            case .name(let name):
                try await alias(for: change.target, scopeContextID: change.scopeContextID)(database) == name
            case .appearance(let look):
                try await appearance(for: change.target, scopeContextID: change.scopeContextID)(database) == look
        }
    }

    private static func store(
        _ database: any Database,
        _ change: KeepTalkingAliasChange,
        blobStore: KeepTalkingBlobStore?
    ) async throws {
        switch change.field {
            case .name(let name):
                try await setAlias(
                    name, for: change.target, scopeContextID: change.scopeContextID, blobStore: blobStore)(database)
            case .appearance(let look):
                try await setAppearance(
                    look, for: change.target, scopeContextID: change.scopeContextID, blobStore: blobStore)(database)
        }
    }
}

extension KeepTalkingAliasChange {
    fileprivate var isEmpty: Bool {
        switch field {
            case .name(let name): name == nil
            case .appearance(let appearance): appearance == nil
        }
    }
}
