#if canImport(IrohLib)
import Foundation
import IrohLib

enum KeepTalkingIrohFraming {
    enum FramingError: LocalizedError {
        case frameTooLarge(bytes: Int, limit: Int)
        case malformedFrame

        var errorDescription: String? {
            switch self {
                case .frameTooLarge(let bytes, let limit): return "Frame of \(bytes) bytes is over \(limit)."
                case .malformedFrame: return "Malformed frame."
            }
        }
    }

    static func readPrefixOrEnd(_ recv: RecvStream) async throws -> Data? {
        let first = try await recv.read(sizeLimit: 4)
        if first.isEmpty { return nil }
        if first.count == 4 { return first }

        return first + (try await recv.readExact(size: UInt32(4 - first.count)))
    }
}
#endif
