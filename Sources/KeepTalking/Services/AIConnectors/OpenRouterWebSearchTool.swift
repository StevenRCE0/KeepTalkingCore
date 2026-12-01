import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum OpenRouterWebSearchToolError: LocalizedError {
    case missingAPIKey
    case invalidEndpoint
    case unsupportedEndpointHost(String?)
    case emptyResponse
    case apiError(Int, String)

    public var errorDescription: String? {
        switch self {
            case .missingAPIKey:
                return "OpenRouter web tools require an API key."
            case .invalidEndpoint:
                return "OpenRouter web tools require a valid endpoint URL."
            case .unsupportedEndpointHost(let host):
                let renderedHost = host ?? "unknown"
                return
                    "OpenRouter web tools require an OpenRouter endpoint. Current host: \(renderedHost)."
            case .emptyResponse:
                return "OpenRouter web tool returned an empty response."
            case .apiError(let code, let message):
                return "OpenRouter web tool failed (\(code)): \(message)"
        }
    }
}

public struct OpenRouterWebSearchTool: KeepTalkingWebSearchTool, KeepTalkingWebFetchTool {
    public init() {}

    private struct WebToolPayload: Encodable {
        struct Parameters: Encodable {
            var engine: String? = nil
            var max_results: Int? = nil
            var max_content_tokens: Int? = nil
        }

        let type: String
        let parameters: Parameters?
    }

    public func makeProvider(
        configuration: WebSearchToolConfiguration
    ) -> KeepTalkingClient.WebSearchProvider {
        { query in
            try await Self.complete(
                configuration: configuration,
                systemPrompt:
                    "Use the available web search tool to answer the user's query with current information. Return a concise summary and include source links in markdown.",
                userContent: query,
                tool: .init(
                    type: "openrouter:web_search",
                    parameters: .init(engine: "exa", max_results: 5)
                )
            )
        }
    }

    public func makeFetchProvider(
        configuration: WebSearchToolConfiguration
    ) -> KeepTalkingClient.WebFetchProvider {
        { url in
            try await Self.complete(
                configuration: configuration,
                systemPrompt:
                    "Use the available web fetch tool to retrieve the URL the user gives. Return the page's title, then its main content as faithfully as possible in markdown, without commentary. If the fetch fails, say why.",
                userContent: url,
                tool: .init(
                    type: "openrouter:web_fetch",
                    parameters: .init(max_content_tokens: 20_000)
                )
            )
        }
    }

    private static func complete(
        configuration: WebSearchToolConfiguration,
        systemPrompt: String,
        userContent: String,
        tool: WebToolPayload
    ) async throws -> String {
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
            ?? "openrouter/auto"

        guard let trimmedAPIKey, !trimmedAPIKey.isEmpty else {
            throw OpenRouterWebSearchToolError.missingAPIKey
        }
        guard
            let trimmedEndpoint,
            !trimmedEndpoint.isEmpty,
            let baseURL = URL(string: trimmedEndpoint)
        else {
            throw OpenRouterWebSearchToolError.invalidEndpoint
        }
        guard ChatCompletionsWebToolSupport.isAllowedHost(baseURL, domain: "openrouter.ai") else {
            throw OpenRouterWebSearchToolError.unsupportedEndpointHost(
                baseURL.host
            )
        }

        let requestURL = ChatCompletionsWebToolSupport.chatCompletionsURL(
            from: baseURL,
            ensureV1: true
        )
        do {
            return try await ChatCompletionsWebToolSupport.complete(
                url: requestURL,
                apiKey: trimmedAPIKey,
                model: selectedModel,
                systemPrompt: systemPrompt,
                userContent: userContent,
                tool: tool
            )
        } catch ChatCompletionsWebToolSupport.RequestError.emptyResponse {
            throw OpenRouterWebSearchToolError.emptyResponse
        } catch ChatCompletionsWebToolSupport.RequestError.apiError(let code, let message) {
            throw OpenRouterWebSearchToolError.apiError(code, message)
        }
    }
}
