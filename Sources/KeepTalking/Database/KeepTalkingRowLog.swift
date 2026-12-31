import FluentKit
import Foundation
import NIOConcurrencyHelpers

enum KeepTalkingRowChange: Sendable, Equatable {
    case rows(Set<UUID>)
    case all

    var isEmpty: Bool { self == .rows([]) }

    func union(_ other: Self) -> Self {
        guard case .rows(let mine) = self, case .rows(let theirs) = other else { return .all }
        return .rows(mine.union(theirs))
    }
}

struct KeepTalkingRowChanges: Sendable, Equatable {
    private(set) var tables: [String: KeepTalkingRowChange] = [:]
    var deletedFrom: Set<String> = []

    var isEmpty: Bool { tables.isEmpty }

    subscript(_ model: any Model.Type) -> KeepTalkingRowChange { tables[model.schema] ?? .rows([]) }

    mutating func insert(_ change: KeepTalkingRowChange, in table: String) {
        guard !change.isEmpty else { return }
        tables[table] = tables[table]?.union(change) ?? change
    }
}

/// Which rows each committed write touched, kept so that `KeepTalkingStored` can ask what it has missed. Nothing else
/// reads it.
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

    init(rowLimit: Int = 512) {
        self.rowLimit = rowLimit
    }

    func missed(
        in tables: Set<String>,
        since cursor: Cursor?
    ) -> (changes: KeepTalkingRowChanges, cursor: Cursor) {
        state.withLockedValue { state in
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

    func recordEverything() {
        state.withLockedValue { state in
            state.version += 1
            state.everythingVersion = state.version
            state.tables = [:]
            writes.send(.everything)
        }
    }

    func record(_ changes: KeepTalkingRowChanges) {
        guard !changes.isEmpty else { return }
        state.withLockedValue { state in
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
