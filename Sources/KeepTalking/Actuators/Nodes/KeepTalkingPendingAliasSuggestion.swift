import FluentKit
import Foundation

/// A suggestion the user hasn't accepted or ignored yet.
public struct KeepTalkingPendingAliasSuggestion: Hashable, Sendable {
    public let target: KeepTalkingMappingTarget
    public let alias: KeepTalkingSharedAlias
}
