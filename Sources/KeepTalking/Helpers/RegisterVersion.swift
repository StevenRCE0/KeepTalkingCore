import Foundation

/// A register's position in its write order: the higher version wins.
///
/// `writer` breaks ties between two nodes that allocated the same counter while
/// partitioned, so both sides compare the same pair and reach the same answer.
public struct KeepTalkingRegisterVersion: Sendable, Equatable, Comparable {
    public let counter: Int
    public let writer: UUID

    public init(counter: Int, writer: UUID) {
        self.counter = counter
        self.writer = writer
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.writer.uuidString.lowercased() < rhs.writer.uuidString.lowercased()
    }

    /// A hybrid logical clock: past every counter seen, and never behind the
    /// wall clock (milliseconds in the high bits), so a later edit wins even
    /// between nodes that never saw each other's rows.
    static func hybridCounter(after maximum: Int?, at date: Date = .now) -> Int {
        max((maximum ?? 0) + 1, hybridCounter(at: date))
    }

    static func hybridCounter(at date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1_000).rounded(.down)) << 16
    }
}
