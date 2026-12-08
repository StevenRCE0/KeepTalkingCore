import AIProxy
import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Backend selection for the Gemini connector. Mirrors `AnthropicConnectorBackend`:
/// each case is a Gemini `generateContent` endpoint, differing only in base URL.
public enum GeminiConnectorBackend: Sendable {
    /// Google's hosted Gemini API.
    /// Default base URL: `https://generativelanguage.googleapis.com`.
    case gemini
    /// A custom base URL serving the Gemini `generateContent` API shape (e.g. a proxy).
    case custom(baseURL: String)
}

/// `AIConnector` implementation backed by the Google Gemini `generateContent` API.
///
/// Takes KT-native `AIMessage` / `KeepTalkingActionToolDefinition` / `AIToolChoice`
/// inputs and translates them straight into `GeminiGenerateContentRequestBody` —
/// no OpenAI intermediate hop. Reasoning is surfaced via `AITurnResult.thinking`.
public actor GeminiConnector: AIConnector {
    public enum ConnectorError: Error, LocalizedError {
        case missingAPIKey
        case invalidEndpoint(String)
        case emptyResponse

        public var errorDescription: String? {
            switch self {
                case .missingAPIKey:
                    return "No API key provided. Set GEMINI_API_KEY (or GOOGLE_API_KEY) or pass apiKey explicitly."
                case .invalidEndpoint(let raw):
                    return "Invalid Gemini endpoint URL: \(raw)"
                case .emptyResponse:
                    return "No candidates in Gemini response."
            }
        }
    }

    private let service: GeminiService
    private let imageFitter = AIImageInputFitter()
    private let apiKey: String
    let modelsURL: URL

    public nonisolated let capabilities: AIConnectorCapabilities = .init(
        supportsNativeToolCalling: true,
        supportsThinking: true
    )

    private static let defaultTimeoutSeconds: UInt = 60
    private static let wallClockTimeoutSeconds: UInt = 480

    public init(
        apiKey: String? = nil,
        endpoint: String? = nil,
        backend: GeminiConnectorBackend = .gemini
    ) throws {
        guard
            let key = apiKey
                ?? ProcessInfo.processInfo.environment["GEMINI_API_KEY"]
                ?? ProcessInfo.processInfo.environment["GOOGLE_API_KEY"],
            !key.isEmpty
        else {
            throw ConnectorError.missingAPIKey
        }

        let resolvedEndpointString: String
        if let endpoint, !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedEndpointString = endpoint
        } else if let envEndpoint = Self.envEndpoint(for: backend) {
            resolvedEndpointString = envEndpoint
        } else {
            resolvedEndpointString = backend.defaultBaseURL
        }

        guard
            let endpointURL = URL(string: resolvedEndpointString),
            endpointURL.host != nil
        else {
            throw ConnectorError.invalidEndpoint(resolvedEndpointString)
        }

        self.apiKey = key
        self.service = AIProxy.geminiDirectService(
            unprotectedAPIKey: key,
            baseURL: endpointURL.absoluteString
        )
        if endpointURL.pathComponents.contains("v1beta") || endpointURL.pathComponents.contains("v1") {
            self.modelsURL = endpointURL.appendingPathComponent("models")
        } else {
            self.modelsURL = endpointURL.appendingPathComponent("v1beta/models")
        }
    }

    /// Gemini's `systemInstruction` is a top-level field, not a mid-conversation role.
    public nonisolated func systemRowPlacement(forModel model: String) -> AISystemRowPlacement {
        .wrappedInUserTurn
    }

    public nonisolated func imageInputPolicy(forModel model: String) -> AIImageInputPolicy {
        .gemini
    }

    // MARK: - listModels

    private struct GeminiModelListResponse: Decodable {
        struct Model: Decodable {
            let name: String
            let supportedGenerationMethods: [String]?
        }
        let models: [Model]?
    }

    private struct GeminiAPIErrorDetail: Decodable { let message: String }
    private struct GeminiAPIErrorWrapper: Decodable { let error: GeminiAPIErrorDetail }

    /// Lists Gemini models supporting `generateContent` available to the configured API key.
    public func listModels() async throws -> [String] {
        var request = URLRequest(url: modelsURL, timeoutInterval: 30)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIProxyError.unsuccessfulRequest(
                statusCode: 0,
                responseBody: "Invalid HTTP response."
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            let message =
                (try? JSONDecoder().decode(GeminiAPIErrorWrapper.self, from: data))
                .map(\.error.message)
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw AIProxyError.unsuccessfulRequest(
                statusCode: http.statusCode,
                responseBody: message
            )
        }
        let result = try JSONDecoder().decode(GeminiModelListResponse.self, from: data)
        return (result.models ?? [])
            .filter { model in
                guard let methods = model.supportedGenerationMethods else { return true }
                return methods.contains("generateContent")
            }
            .map { model in
                model.name.hasPrefix("models/")
                    ? String(model.name.dropFirst("models/".count))
                    : model.name
            }
            .sorted()
    }

    // MARK: - completeTurn

    public func completeTurn(
        messages: [AIMessage],
        tools: [KeepTalkingActionToolDefinition],
        model: String,
        toolChoice: AIToolChoice? = nil,
        stage: AIStage,
        configuration: AITurnConfiguration? = nil,
        toolExecutor: (
            @Sendable ([AIToolCall]) async throws -> [AIMessage]
        )? = nil
    ) async throws -> AITurnResult {
        let messages = imageFitter.fitted(messages, policy: imageInputPolicy(forModel: model))
        let (systemInstruction, contents) = Self.translateMessages(messages)
        let functionDeclarations = tools.map(Self.translateTool(_:))
        let geminiTools: [GeminiGenerateContentRequestBody.Tool]? =
            functionDeclarations.isEmpty ? nil : [.functionDeclarations(functionDeclarations)]
        let toolConfig =
            functionDeclarations.isEmpty ? nil : toolChoice.map(Self.translateToolChoice(_:))

        let generationConfig = Self.makeGenerationConfig(from: configuration)

        let body = GeminiGenerateContentRequestBody(
            contents: contents,
            generationConfig: generationConfig,
            systemInstruction: systemInstruction,
            toolConfig: toolConfig,
            tools: geminiTools
        )

        let response = try await awaitTurnRequest(
            wallClockSeconds: Self.wallClockTimeoutSeconds
        ) { [service] in
            try await service.generateContentRequest(
                body: body,
                model: model,
                secondsToWait: Self.defaultTimeoutSeconds
            )
        }

        return Self.translateResponse(response)
    }

    // MARK: - Message Translation

    /// Splits a KT-native message history into:
    /// - Gemini's top-level `systemInstruction` (all `.system` rows before the first
    ///   non-system row)
    /// - `contents` (`user` / `model` turns). Any `.system` row after the first
    ///   dialogue row stays in place as a `<system>`-wrapped `user` turn.
    static func translateMessages(
        _ messages: [AIMessage]
    ) -> (
        GeminiGenerateContentRequestBody.SystemInstruction?,
        [GeminiGenerateContentRequestBody.Content]
    ) {
        var systemTexts: [String] = []
        var contents: [GeminiGenerateContentRequestBody.Content] = []
        let firstDialogueIndex = messages.firstIndex { $0.role != .system } ?? messages.endIndex

        // Track toolCallID -> function name so `.tool` responses match their `functionCall`.
        var toolNamesByCallID: [String: String] = [:]
        for message in messages where message.role == .assistant {
            for call in message.toolCalls {
                toolNamesByCallID[call.id] = call.name
            }
        }

        for (index, message) in messages.enumerated() {
            switch message.role {
                case .system where index < firstDialogueIndex:
                    let text = message.content?.text ?? ""
                    if !text.isEmpty {
                        systemTexts.append(text)
                    }

                case .system:
                    let wrapped = AISystemRowPlacement.wrapped(message.content?.text ?? "")
                    appendUserParts([.text(wrapped)], to: &contents)

                case .user:
                    let parts = translateUserContent(message.content)
                    appendUserParts(parts.isEmpty ? [.text("")] : parts, to: &contents)

                case .assistant:
                    var parts: [GeminiGenerateContentRequestBody.Content.Part] = []
                    let text = message.content?.text ?? ""
                    if !text.isEmpty {
                        parts.append(.text(text))
                    }
                    for call in message.toolCalls {
                        parts.append(
                            .functionCall(
                                name: call.name,
                                args: parseJSONObject(call.argumentsJSON)
                            )
                        )
                    }
                    if parts.isEmpty {
                        parts.append(.text(""))
                    }
                    contents.append(.init(parts: parts, role: "model"))

                case .tool:
                    let toolName =
                        message.toolCallID.flatMap { toolNamesByCallID[$0] }
                        ?? message.name
                        ?? message.toolCallID
                        ?? "tool"
                    let payloadText = message.content?.text ?? ""
                    let responseObj: [String: AIProxyJSONValue] =
                        parseJSONObject(payloadText) ?? ["result": .string(payloadText)]
                    appendUserParts(
                        [.functionResponse(name: toolName, response: responseObj)],
                        to: &contents
                    )
            }
        }

        let systemInstruction: GeminiGenerateContentRequestBody.SystemInstruction? =
            systemTexts.isEmpty
            ? nil
            : .init(parts: [.text(systemTexts.joined(separator: "\n\n"))])
        return (systemInstruction, contents)
    }

    private static func appendUserParts(
        _ parts: [GeminiGenerateContentRequestBody.Content.Part],
        to contents: inout [GeminiGenerateContentRequestBody.Content]
    ) {
        if let last = contents.last, last.role == "user" {
            contents[contents.count - 1] = .init(parts: last.parts + parts, role: "user")
        } else {
            contents.append(.init(parts: parts, role: "user"))
        }
    }

    private static func translateUserContent(
        _ content: AIMessage.Content?
    ) -> [GeminiGenerateContentRequestBody.Content.Part] {
        switch content {
            case .none:
                return []
            case .text(let s):
                return [.text(s)]
            case .parts(let parts):
                return parts.map { part in
                    switch part {
                        case .text(let s):
                            return .text(s)
                        case .imageURL(let url):
                            if let decoded = decodeDataURL(url) {
                                return .inline(data: decoded.data, mimeType: decoded.mimeType)
                            }
                            if url.scheme == "http" || url.scheme == "https" {
                                return .file(url: url, mimeType: "image/jpeg")
                            }
                            return .text("[unsupported image URL: \(url.absoluteString)]")
                        case .inputAudio(let data, let format):
                            let mimeType = format.contains("/") ? format : "audio/\(format)"
                            return .inline(data: data, mimeType: mimeType)
                    }
                }
        }
    }

    private static func decodeDataURL(_ url: URL) -> (data: Data, mimeType: String)? {
        let raw = url.absoluteString
        guard
            raw.hasPrefix("data:"),
            let comma = raw.firstIndex(of: ","),
            let semicolon = raw.range(of: ";base64", range: raw.startIndex..<comma)
        else {
            return nil
        }
        let mimeType = String(raw[raw.index(raw.startIndex, offsetBy: 5)..<semicolon.lowerBound])
        let base64 = String(raw[raw.index(after: comma)...])
        guard !mimeType.isEmpty, let data = Data(base64Encoded: base64) else {
            return nil
        }
        return (data, mimeType)
    }

    private static func parseJSONObject(_ raw: String) -> [String: AIProxyJSONValue]? {
        guard
            !raw.isEmpty,
            let data = raw.data(using: .utf8),
            let decoded = try? JSONDecoder().decode([String: AIProxyJSONValue].self, from: data)
        else {
            return nil
        }
        return decoded
    }

    // MARK: - Tool & Config Translation

    private static func translateTool(
        _ tool: KeepTalkingActionToolDefinition
    ) -> GeminiGenerateContentRequestBody.Tool.FunctionDeclaration {
        .init(
            name: tool.functionName,
            description: tool.description,
            parameters: sanitizeSchema(tool.parameters)
        )
    }

    /// Strips JSON Schema keys (`$schema`, `additionalProperties`) that Gemini's
    /// OpenAPI 3.03 `FunctionDeclaration.parameters` schema rejects.
    static func sanitizeSchema(_ schema: [String: AIProxyJSONValue]) -> [String: AIProxyJSONValue] {
        var result: [String: AIProxyJSONValue] = [:]
        for (key, value) in schema {
            if key == "$schema" || key == "additionalProperties" { continue }
            result[key] = sanitizeSchemaValue(value)
        }
        return result
    }

    private static func sanitizeSchemaValue(_ value: AIProxyJSONValue) -> AIProxyJSONValue {
        switch value {
            case .object(let dict):
                return .object(sanitizeSchema(dict))
            case .array(let items):
                return .array(items.map(sanitizeSchemaValue))
            default:
                return value
        }
    }

    private static func translateToolChoice(
        _ choice: AIToolChoice
    ) -> GeminiGenerateContentRequestBody.ToolConfig {
        let config: GeminiGenerateContentRequestBody.ToolConfig.FunctionCallingConfig
        switch choice {
            case .none:
                config = .init(mode: .noFunction)
            case .auto:
                config = .init(mode: .auto)
            case .required:
                config = .init(mode: .anyFunction)
            case .specific(let name):
                config = .init(allowedFunctionNames: [name], mode: .anyFunction)
        }
        return .init(functionCallingConfig: config)
    }

    private static func makeGenerationConfig(
        from configuration: AITurnConfiguration?
    ) -> GeminiGenerateContentRequestBody.GenerationConfig? {
        guard let configuration else { return nil }

        let responseMimeType: String?
        let responseSchema: [String: AIProxyJSONValue]?
        switch configuration.responseFormat {
            case .none, .text:
                responseMimeType = nil
                responseSchema = nil
            case .jsonObject:
                responseMimeType = "application/json"
                responseSchema = nil
            case .jsonSchema(_, _, let schema, _):
                responseMimeType = "application/json"
                responseSchema = schema.map(sanitizeSchema)
        }

        let thinkingConfig = translateThinking(configuration.reasoning)

        if configuration.maxOutputTokens == nil,
            configuration.temperature == nil,
            configuration.topP == nil,
            responseMimeType == nil,
            responseSchema == nil,
            thinkingConfig == nil
        {
            return nil
        }

        return .init(
            maxOutputTokens: configuration.maxOutputTokens,
            temperature: configuration.temperature,
            topP: configuration.topP,
            responseMimeType: responseMimeType,
            responseSchema: responseSchema,
            thinkingConfig: thinkingConfig
        )
    }

    private static func translateThinking(
        _ reasoning: AIReasoning?
    ) -> GeminiGenerateContentRequestBody.GenerationConfig.ThinkingConfig? {
        guard let reasoning, let effort = reasoning.effort else { return nil }
        switch effort {
            case .noReasoning:
                return .init(thinkingBudget: 0)
            case .minimal:
                return .init(thinkingBudget: 1024, includeThoughts: true)
            case .low:
                return .init(thinkingBudget: 2048, includeThoughts: true)
            case .medium:
                return .init(thinkingBudget: 8192, includeThoughts: true)
            case .high:
                return .init(thinkingBudget: 16384, includeThoughts: true)
            case .xhigh:
                return .init(thinkingBudget: 24576, includeThoughts: true)
        }
    }

    // MARK: - Response Translation

    static func translateResponse(
        _ response: GeminiGenerateContentResponseBody
    ) -> AITurnResult {
        var assistantText: String? = nil
        var thinking: String? = nil
        var toolCalls: [AIToolCall] = []

        if let parts = response.candidates?.first?.content?.parts {
            for part in parts {
                switch part {
                    case .text(let text):
                        assistantText = (assistantText.map { "\($0)\n" } ?? "") + text
                    case .thought(let thought):
                        thinking = (thinking.map { "\($0)\n" } ?? "") + thought
                    case .functionCall(let name, let args):
                        toolCalls.append(
                            AIToolCall(
                                id: UUID().uuidString,
                                name: name,
                                argumentsJSON: serializeToolInput(args ?? [:])
                            )
                        )
                    case .inlineData:
                        continue
                }
            }
        }

        let usage = response.usageMetadata.map { meta in
            AITurnUsage(
                inputTokens: meta.promptTokenCount ?? 0,
                outputTokens: meta.candidatesTokenCount ?? 0,
                cacheReadTokens: meta.cachedContentTokenCount ?? 0,
                reasoningTokens: meta.thoughtsTokenCount
            )
        }

        return AITurnResult(
            assistantText: assistantText,
            thinking: thinking,
            toolCalls: toolCalls,
            usage: usage
        )
    }

    private static func serializeToolInput(_ input: [String: any Sendable]) -> String {
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: input,
                options: [.sortedKeys]
            ),
            let str = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return str
    }

    private static func envEndpoint(for backend: GeminiConnectorBackend) -> String? {
        let env = ProcessInfo.processInfo.environment
        switch backend {
            case .gemini:
                return env["KT_GEMINI_ENDPOINT"]
                    ?? env["GEMINI_BASE_URL"]
            case .custom(let baseURL):
                if !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
                return env["KT_GEMINI_ENDPOINT"]
                    ?? env["GEMINI_BASE_URL"]
        }
    }
}

extension GeminiConnectorBackend {
    fileprivate var defaultBaseURL: String {
        switch self {
            case .gemini: return "https://generativelanguage.googleapis.com"
            case .custom(let baseURL): return baseURL
        }
    }
}
