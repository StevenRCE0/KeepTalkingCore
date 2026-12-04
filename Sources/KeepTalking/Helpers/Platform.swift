import Foundation

public struct KeepTalkingPlatform: Codable, Hashable, Equatable, Sendable {
    public let rawValue: String

    public static let apple = Self(rawValue: "apple")
    public static let gtk = Self(rawValue: "gtk")

    #if canImport(Darwin)
    public static let current = apple
    #endif
}
