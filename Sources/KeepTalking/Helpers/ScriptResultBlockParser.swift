import Foundation

/// Parses the structured result text emitted by `SkillManager+ToolCalls.swift`
/// (`command: ...\nexit_code: N\nstdout: ...\nstderr: ...\nsummary: ...`).
enum ScriptResultBlockParser {
    private static let keys = ["command", "exit_code", "stdout", "stderr", "summary"]

    static func parseFields(_ text: String) -> [(key: String, value: String)] {
        guard text.hasPrefix("command:") else { return [] }

        var ranges: [(key: String, range: Range<String.Index>)] = []
        for key in keys {
            if let r = text.range(of: "\n\(key):") ?? text.range(of: "\(key):") {
                ranges.append((key, r))
            }
        }
        guard !ranges.isEmpty else { return [] }
        ranges.sort { $0.range.lowerBound < $1.range.lowerBound }

        var fields: [(key: String, value: String)] = []
        fields.reserveCapacity(ranges.count)
        for (i, entry) in ranges.enumerated() {
            let valueStart = entry.range.upperBound
            let valueEnd = i + 1 < ranges.count ? ranges[i + 1].range.lowerBound : text.endIndex
            let raw = text[valueStart..<valueEnd]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            fields.append((entry.key, raw.isEmpty ? "<empty>" : raw))
        }
        return fields
    }

    static func parseParameters(_ text: String) -> [String: String] {
        Dictionary(parseFields(text), uniquingKeysWith: { _, latest in latest })
    }
}
