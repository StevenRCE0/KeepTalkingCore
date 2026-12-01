import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum OpenAIWebSearchToolError: LocalizedError {
    case missingAPIKey
    case invalidEndpoint
    case emptyResponse
    case apiError(Int, String)

    public var errorDescription: String? {
        switch self {
            case .missingAPIKey:
                return "OpenAI web search requires an API key."
            case .invalidEndpoint:
                return "OpenAI web search requires a valid endpoint URL."
            case .emptyResponse:
                return "OpenAI web search returned an empty response."
            case .apiError(let code, let message):
                return "OpenAI web search failed (\(code)): \(message)"
        }
    }
}

/// Server-side web search for OpenAI-compatible Chat Completions endpoints
/// that accept the xiaomimimo-style typed tool block:
///
/// ```json
/// "tools": [{
///   "type": "web_search",
///   "max_keyword": 3,
///   "force_search": true,
///   "limit": 1
/// }]
/// ```
///
/// Mirrors `OpenRouterWebSearchTool` — issues a one-shot chat completion with
/// the web_search tool attached and returns the assistant's text content.
public struct OpenAIWebSearchTool: KeepTalkingWebSearchTool {
    public init() {}

    private struct WebSearchToolPayload: Encodable {
        let type: String
        let max_keyword: Int
        let force_search: Bool
        let limit: Int
    }

    public func makeProvider(
        configuration: WebSearchToolConfiguration
    ) -> KeepTalkingClient.WebSearchProvider {
        let trimmedAPIKey = configuration.apiKey?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let trimmedEndpoint = configuration.endpoint?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let resolvedModel = configuration.model?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let selectedModel =
            (resolvedModel?.isEmpty == false ? resolvedModel : nil)
            ?? "gpt-4o-mini"

        return { query in
            guard let trimmedAPIKey, !trimmedAPIKey.isEmpty else {
                throw OpenAIWebSearchToolError.missingAPIKey
            }
            guard
                let trimmedEndpoint,
                !trimmedEndpoint.isEmpty,
                let baseURL = URL(string: trimmedEndpoint)
            else {
                throw OpenAIWebSearchToolError.invalidEndpoint
            }

            let requestURL = ChatCompletionsWebToolSupport.chatCompletionsURL(
                from: baseURL,
                ensureV1: false
            )
            do {
                return try await ChatCompletionsWebToolSupport.complete(
                    url: requestURL,
                    apiKey: trimmedAPIKey,
                    model: selectedModel,
                    systemPrompt:
                        "Use the available web search tool to answer the user's query with current information. Return a concise summary and include source links in markdown.",
                    userContent: query,
                    tool: WebSearchToolPayload(
                        type: "web_search",
                        max_keyword: 3,
                        force_search: true,
                        limit: 1
                    )
                )
            } catch ChatCompletionsWebToolSupport.RequestError.emptyResponse {
                throw OpenAIWebSearchToolError.emptyResponse
            } catch ChatCompletionsWebToolSupport.RequestError.apiError(let code, let message) {
                throw OpenAIWebSearchToolError.apiError(code, message)
            }
        }
    }
}
