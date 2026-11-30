import Foundation
import MCP

extension String {
    func prefix(utf8Bytes limit: Int) -> Substring {
        guard utf8.count > limit else { return self[...] }
        var end = utf8.index(startIndex, offsetBy: max(0, limit))
        while end > startIndex, end.samePosition(in: unicodeScalars) == nil {
            end = utf8.index(before: end)
        }
        return self[..<end]
    }

    func clipped(toUTF8Bytes limit: Int, hint: String) -> String {
        let total = utf8.count
        guard total > limit else { return self }
        let kept = prefix(utf8Bytes: limit)
        return kept + "\n…[output truncated: showed \(kept.utf8.count) of \(total) bytes. \(hint)]"
    }
}

extension Array where Element == Tool.Content {
    func clippedText(toUTF8Bytes budget: Int) -> [Tool.Content] {
        let hint = "Narrow the request to see the rest."
        var remaining = budget
        var clippedAny = false
        var out: [Tool.Content] = []
        for item in self {
            guard case .text(let text, let annotations, let meta) = item else {
                out.append(item)
                continue
            }
            let size = text.utf8.count
            if size <= remaining {
                remaining -= size
                out.append(item)
            } else if !clippedAny {
                clippedAny = true
                out.append(
                    .text(
                        text: text.clipped(toUTF8Bytes: remaining, hint: hint),
                        annotations: annotations, _meta: meta))
                remaining = 0
            }
        }
        return out
    }
}
