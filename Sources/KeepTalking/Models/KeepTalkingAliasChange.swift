import Foundation

/// One synced change to what the user calls something, or how it looks to them. Without a scope it applies everywhere.
public struct KeepTalkingAliasChange: Codable, Sendable, Hashable {
    public enum Field: Codable, Sendable, Hashable {
        case name(String?)
        case appearance(KeepTalkingMappingAppearance?)

        var path: String {
            switch self {
                case .name: "name"
                case .appearance: "appearance"
            }
        }
    }

    public let field: Field
    public let target: KeepTalkingMappingTarget
    public let scopeContextID: UUID?

    public init(_ field: Field, for target: KeepTalkingMappingTarget, scopeContextID: UUID? = nil) {
        self.field =
            switch field {
                case .name(let name): .name(KeepTalkingMapping.normalizeOptional(name))
                case .appearance(let appearance): .appearance(KeepTalkingMapping.normalizeAppearance(appearance))
            }
        self.target = target
        self.scopeContextID = scopeContextID
    }

    var subject: String {
        let scope = scopeContextID.map { "context/\($0.uuidString.lowercased())" }
        return [scope, target.path, "alias", field.path].compactMap(\.self).joined(separator: "/")
    }

    /// The transaction that carries the change to the user's other devices. Nil for a thread, whose ID means nothing
    /// elsewhere because every device makes its own rows, and for an action, which its host already describes.
    var transaction: KeepTalkingDirectTransactionBody? {
        switch (target, field) {
            case (.thread, _), (.action, _): nil
            case (.context(let contextID), .name(let name)) where scopeContextID == nil:
                .contextName(contextID: contextID, name: name)
            default: .alias(self)
        }
    }
}

extension KeepTalkingMappingTarget {
    fileprivate var path: String {
        let kind =
            switch self {
                case .node: "node"
                case .context: "context"
                case .thread: "thread"
                case .action: "action"
            }
        return "\(kind)/\(id.uuidString.lowercased())"
    }
}
