import Foundation
import MCP

extension AITurnResult {
    /// Converts this turn result into an assistant `AIMessage`, returning `nil`
    /// when both trimmed assistant text and tool calls are empty.
    func asAssistantMessage() -> AIMessage? {
        let trimmed = assistantText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyText = trimmed.flatMap { $0.isEmpty ? nil : $0 }
        if nonEmptyText == nil, toolCalls.isEmpty {
            return nil
        }
        return AIMessage(
            role: .assistant,
            content: nonEmptyText.map { .text($0) },
            toolCalls: toolCalls
        )
    }
}

enum ToolArgumentDecoding {
    static func decodeJSONObject(
        _ raw: String,
        onInvalid: (String) -> any Error
    ) throws -> [String: Value] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [:]
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw onInvalid(raw)
        }
        do {
            return try JSONDecoder().decode([String: Value].self, from: data)
        } catch {
            throw onInvalid(raw)
        }
    }

    static func unwrappingNestedArguments(_ arguments: [String: Value]) -> [String: Value] {
        if let nested = arguments["arguments"]?.objectValue {
            return nested
        }
        if let nested = arguments["params"]?.objectValue {
            return nested
        }
        return arguments
    }
}
