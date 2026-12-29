import Foundation

/// An array on the wire that skips elements this build can't read, so a newer
/// peer's kinds don't cost the ones it can.
public struct KeepTalkingLenientList<Element: Codable & Sendable>: Codable, Sendable, ExpressibleByArrayLiteral {
    public let elements: [Element]

    public init(_ elements: [Element]) {
        self.elements = elements
    }

    public init(arrayLiteral elements: Element...) {
        self.elements = elements
    }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            let nested = try container.superDecoder()
            if let element = try? Element(from: nested) { elements.append(element) }
        }
        self.elements = elements
    }

    public func encode(to encoder: any Encoder) throws {
        try elements.encode(to: encoder)
    }
}

extension KeepTalkingLenientList: Equatable where Element: Equatable {}
