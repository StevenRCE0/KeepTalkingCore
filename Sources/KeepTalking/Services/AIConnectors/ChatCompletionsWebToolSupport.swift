import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared Chat Completions HTTP request/response handling for OpenAI-compatible
/// and OpenRouter web search / fetch tools.
enum ChatCompletionsWebToolSupport {
    enum RequestError: Error {
        case emptyResponse
        case apiError(Int, String)
    }

    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct RequestBody<Tool: Encodable>: Encodable {
        let model: String
        let messages: [Message]
        let tools: [Tool]
    }

    struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: MessageContent?
            }

            let message: Message
        }

        let choices: [Choice]
    }

    struct APIErrorBody: Decodable {
        struct APIError: Decodable {
            let message: String
        }

        let error: APIError
    }

    enum MessageContent: Decodable {
        struct Part: Decodable {
            let text: String?
        }

        case string(String)
        case parts([Part])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let stringValue = try? container.decode(String.self) {
                self = .string(stringValue)
                return
            }
            self = .parts(try container.decode([Part].self))
        }

        var textValue: String {
            switch self {
                case .string(let value):
                    return value
                case .parts(let parts):
                    return parts.compactMap(\.text).joined(separator: "\n")
            }
        }
    }

    static func isAllowedHost(_ url: URL, domain: String) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let normalizedDomain = domain.lowercased()
        return host == normalizedDomain || host.hasSuffix(".\(normalizedDomain)")
    }

    static func chatCompletionsURL(from baseURL: URL, ensureV1: Bool) -> URL {
        var url = baseURL
        let components = url.pathComponents
        if components.count >= 2 && Array(components.suffix(2)) == ["chat", "completions"] {
            return url
        }
        if ensureV1 && !components.contains("v1") {
            url.appendPathComponent("v1")
        }
        url.appendPathComponent("chat")
        url.appendPathComponent("completions")
        return url
    }

    static func complete<Tool: Encodable>(
        url: URL,
        apiKey: String,
        model: String,
        systemPrompt: String,
        userContent: String,
        tool: Tool,
        timeoutInterval: TimeInterval = 60
    ) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: timeoutInterval)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            RequestBody(
                model: model,
                messages: [
                    .init(role: "system", content: systemPrompt),
                    .init(role: "user", content: userContent),
                ],
                tools: [tool]
            )
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RequestError.apiError(0, "Invalid HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let parsed =
                (try? JSONDecoder().decode(APIErrorBody.self, from: data))
                .map(\.error.message)
            let raw = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 }
            let message =
                parsed
                ?? raw
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw RequestError.apiError(http.statusCode, message)
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        let content =
            decoded.choices.first?.message.content.map(\.textValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let content, !content.isEmpty else {
            throw RequestError.emptyResponse
        }
        return content
    }
}
