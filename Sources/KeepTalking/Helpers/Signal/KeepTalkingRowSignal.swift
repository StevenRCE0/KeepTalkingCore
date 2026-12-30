import FluentKit
import Foundation
import NIOConcurrencyHelpers

public enum KeepTalkingRowChange: Sendable, Equatable {
    case rows(Set<UUID>)
    case all

    public var isEmpty: Bool { self == .rows([]) }

    public func union(_ other: Self) -> Self {
        guard case .rows(let mine) = self, case .rows(let theirs) = other else { return .all }
        return .rows(mine.union(theirs))
    }
}

public struct KeepTalkingRowChanges: Sendable, Equatable {
    public private(set) var tables: [String: KeepTalkingRowChange] = [:]
    var deletedFrom: Set<String> = []

    public subscript(_ model: any Model.Type) -> KeepTalkingRowChange? { tables[model.schema] }

    mutating func insert(_ change: KeepTalkingRowChange, in table: String) {
        guard !change.isEmpty else { return }
        tables[table] = tables[table]?.union(change) ?? change
    }
}

/// Every committed write to a store: pushed as it lands, and kept so a reader can ask what it has missed.
public final class KeepTalkingRowSignal: KeepTalkingObservable, Sendable {
    public struct Cursor: Sendable {
        fileprivate let signal: ObjectIdentifier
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

    private let signal = KeepTalkingSignal<KeepTalkingRowChanges>()
    private let state = NIOLockedValueBox(State())
    private let rowLimit: Int

    init(rowLimit: Int = 512) {
        self.rowLimit = rowLimit
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable (KeepTalkingRowChanges) -> Void
    ) -> KeepTalkingSignalSubscription {
        signal.observe(handler)
    }

    public var values: AsyncStream<KeepTalkingRowChanges> { signal.values }

    public func changes(
        in models: [any Model.Type],
        since cursor: Cursor?
    ) -> (change: KeepTalkingRowChange, cursor: Cursor) {
        state.withLockedValue { state in
            let now = Cursor(signal: ObjectIdentifier(self), version: state.version)
            guard let cursor, cursor.signal == now.signal, cursor.version >= state.everythingVersion else {
                return (.all, now)
            }
            let change = models.reduce(KeepTalkingRowChange.rows([])) { change, model in
                guard let table = state.tables[model.schema] else { return change }
                guard table.wholeVersion <= cursor.version else { return .all }
                return change.union(.rows(Set(table.rowVersions.lazy.filter { $0.value > cursor.version }.map(\.key))))
            }
            return (change, now)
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
        }
    }

    func record(_ changes: KeepTalkingRowChanges) {
        guard !changes.tables.isEmpty else { return }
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
            signal.send(changes)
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
