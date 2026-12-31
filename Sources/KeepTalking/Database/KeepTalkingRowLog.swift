import FluentKit
import Foundation
import Logging
import NIOConcurrencyHelpers

enum KeepTalkingRowChange: Sendable, Equatable, Codable {
    case rows(Set<UUID>)
    case all

    var isEmpty: Bool { self == .rows([]) }

    func union(_ other: Self) -> Self {
        guard case .rows(let mine) = self, case .rows(let theirs) = other else { return .all }
        return .rows(mine.union(theirs))
    }
}

/// Which rows of which tables were written.
public struct KeepTalkingRowChanges: Sendable, Equatable, Codable {
    private(set) var tables: [String: KeepTalkingRowChange] = [:]
    /// Tables a row was deleted from, whose deletion can cascade into others.
    var deletedFrom: Set<String> = []
    private(set) var isEverything = false

    var isEmpty: Bool { tables.isEmpty && !isEverything }

    /// Any row of any table.
    public static let everything: Self = {
        var changes = Self()
        changes.isEverything = true
        return changes
    }()

    public static func rows(_ ids: Set<UUID>, of model: any Model.Type, deleted: Bool = false) -> Self {
        Self(.rows(ids), of: model, deleted: deleted)
    }

    public static func all(of model: any Model.Type, deleted: Bool = false) -> Self {
        Self(.all, of: model, deleted: deleted)
    }

    init() {}

    private init(_ change: KeepTalkingRowChange, of model: any Model.Type, deleted: Bool) {
        insert(change, in: model.schema)
        if deleted { deletedFrom = [model.schema] }
    }

    mutating func merge(_ other: Self) {
        for (table, change) in other.tables { insert(change, in: table) }
        deletedFrom.formUnion(other.deletedFrom)
        isEverything = isEverything || other.isEverything
    }

    subscript(_ model: any Model.Type) -> KeepTalkingRowChange { tables[model.schema] ?? .rows([]) }

    mutating func insert(_ change: KeepTalkingRowChange, in table: String) {
        guard !change.isEmpty else { return }
        tables[table] = tables[table]?.union(change) ?? change
    }
}

/// Which rows each committed write touched, kept so that `KeepTalkingStored` can ask what it has missed. Every write
/// gets here through `register(_:)`: Fluent's on their own, and a guest store's through the owner's mailbox.
public final class KeepTalkingRowLog: Sendable {
    enum Written: Sendable, Equatable {
        case tables(Set<String>)
        case everything

        func touches(_ watched: Set<String>) -> Bool {
            switch self {
                case .tables(let names): !names.isDisjoint(with: watched)
                case .everything: true
            }
        }
    }

    struct Cursor: Sendable {
        fileprivate let version: Int
    }

    private struct Table {
        var wholeVersion = 0
        var rowVersions: [UUID: Int] = [:]
    }

    private struct State {
        var version = 0
        var everythingVersion = 0
        var tables: [String: Table] = [:]
        var dependents: [String: Set<String>] = [:]
    }

    /// The tables of each commit.
    let writes = KeepTalkingSignal<Written>()
    private let state = NIOLockedValueBox(State())
    private let rowLimit: Int
    private let role: KeepTalkingStoreRole
    private let mailbox: KeepTalkingMutationMailbox?

    init(rowLimit: Int = 512, role: KeepTalkingStoreRole = .owner, mailbox: KeepTalkingMutationMailbox? = nil) {
        self.rowLimit = rowLimit
        self.role = role
        self.mailbox = mailbox
    }

    /// Takes in what guests write from now on, and what they wrote while nobody was listening.
    func listenToGuests() throws {
        guard role == .owner, let mailbox else { return }
        try mailbox.onPost { [weak self] in self?.takeInGuestWrites() }
        takeInGuestWrites()
    }

    private func takeInGuestWrites() {
        guard role == .owner else { return }
        mailbox?.take(add)
    }

    func missed(
        in tables: Set<String>,
        since cursor: Cursor?
    ) -> (changes: KeepTalkingRowChanges, cursor: Cursor) {
        takeInGuestWrites()
        return state.withLockedValue { state in
            var changes = KeepTalkingRowChanges()
            for name in tables {
                guard let cursor, cursor.version >= state.everythingVersion else {
                    changes.insert(.all, in: name)
                    continue
                }
                guard let table = state.tables[name] else { continue }
                guard table.wholeVersion <= cursor.version else {
                    changes.insert(.all, in: name)
                    continue
                }
                changes.insert(
                    .rows(Set(table.rowVersions.lazy.filter { $0.value > cursor.version }.map(\.key))), in: name)
            }
            return (changes, Cursor(version: state.version))
        }
    }

    func setDependents(_ dependents: [String: Set<String>]) {
        state.withLockedValue { $0.dependents = dependents }
    }

    /// Tells every signal that these rows were written, once the write has been committed. Fluent writes to this store
    /// are registered already; call it for one made any other way, such as raw SQL.
    public func register(_ changes: KeepTalkingRowChanges) {
        guard !changes.isEmpty else { return }
        add(changes)
        guard role == .guest else { return }
        do {
            try mailbox?.post(changes)
        } catch {
            Logger(label: "KeepTalking.RowLog").error("the owner won't hear of a write: \(error)")
        }
    }

    private func add(_ changes: KeepTalkingRowChanges) {
        state.withLockedValue { state in
            guard !changes.isEverything else {
                state.version += 1
                state.everythingVersion = state.version
                state.tables = [:]
                writes.send(.everything)
                return
            }
            let changes = Self.addingDependents(to: changes, of: state.dependents)
            state.version += 1
            for (name, change) in changes.tables {
                var table = state.tables[name] ?? Table()
                if case .rows(let rows) = change {
                    for row in rows { table.rowVersions[row] = state.version }
                }
                if change == .all || table.rowVersions.count > rowLimit {
                    table = Table(wholeVersion: state.version)
                }
                state.tables[name] = table
            }
            writes.send(.tables(Set(changes.tables.keys)))
        }
    }

    private static func addingDependents(
        to changes: KeepTalkingRowChanges,
        of dependents: [String: Set<String>]
    ) -> KeepTalkingRowChanges {
        var changes = changes
        var pending = Array(changes.deletedFrom)
        var seen: Set<String> = []
        while let table = pending.popLast() {
            guard seen.insert(table).inserted else { continue }
            for dependent in dependents[table] ?? [] {
                changes.insert(.all, in: dependent)
                pending.append(dependent)
            }
        }
        return changes
    }
}
