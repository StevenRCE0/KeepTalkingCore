import AIProxy
import Foundation
import Testing

@testable import KeepTalkingSDK

@Suite
struct GeminiConnectorTests {
    @Test("translateMessages hoists leading system rows and maps tool calls and responses")
    func translateMessagesAndTools() throws {
        let messages: [AIMessage] = [
            .system("You are helpful."),
            .user("Check the weather in Tokyo."),
            .system("Mid-turn context note."),
            AIMessage(
                role: .assistant,
                content: nil,
                toolCalls: [
                    AIToolCall(
                        id: "call_1",
                        name: "get_weather",
                        argumentsJSON: #"{"city":"Tokyo"}"#
                    )
                ]
            ),
            .tool(
                #"{"tempC":22}"#,
                toolCallID: "call_1"
            ),
        ]

        let (systemInstruction, contents) = GeminiConnector.translateMessages(messages)
        let encodedSystem = try String(data: JSONEncoder().encode(systemInstruction), encoding: .utf8)
        #expect(encodedSystem?.contains("You are helpful.") == true)

        #expect(contents.count == 3)
        #expect(contents[0].role == "user")
        #expect(contents[1].role == "model")
        #expect(contents[2].role == "user")

        let encodedContents = try String(data: JSONEncoder().encode(contents), encoding: .utf8)
        #expect(encodedContents?.contains("<system>") == true)
        #expect(encodedContents?.contains("Mid-turn context note.") == true)
        #expect(encodedContents?.contains(#""functionCall""#) == true)
        #expect(encodedContents?.contains(#""get_weather""#) == true)
        #expect(encodedContents?.contains(#""functionResponse""#) == true)
        #expect(encodedContents?.contains(#""tempC":22"#) == true)
    }

    @Test("sanitizeSchema removes $schema and additionalProperties recursively")
    func sanitizeSchemaStripsUnsupportedKeys() {
        let schema: [String: AIProxyJSONValue] = [
            "$schema": .string("http://json-schema.org/draft-07/schema#"),
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "nested": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                ])
            ]),
        ]

        let sanitized = GeminiConnector.sanitizeSchema(schema)
        #expect(sanitized["$schema"] == nil)
        #expect(sanitized["additionalProperties"] == nil)
        if case .string(let topType)? = sanitized["type"] {
            #expect(topType == "object")
        } else {
            Issue.record("Expected top-level type string")
        }
        if case .object(let props)? = sanitized["properties"],
            case .object(let nested)? = props["nested"],
            case .string(let nestedType)? = nested["type"]
        {
            #expect(nested["additionalProperties"] == nil)
            #expect(nestedType == "object")
        } else {
            Issue.record("Expected nested properties object")
        }
    }

    @Test("translateResponse extracts text, thoughts, tool calls, and usage")
    func translateResponseParts() throws {
        let json = """
            {
              "candidates": [
                {
                  "content": {
                    "role": "model",
                    "parts": [
                      { "thought": true, "text": "Let me check." },
                      { "text": "Calling weather tool." },
                      { "functionCall": { "name": "get_weather", "args": { "city": "Tokyo" } } }
                    ]
                  }
                }
              ],
              "usageMetadata": {
                "promptTokenCount": 100,
                "candidatesTokenCount": 25,
                "cachedContentTokenCount": 40,
                "thoughtsTokenCount": 12
              }
            }
            """
        let body = try JSONDecoder().decode(
            GeminiGenerateContentResponseBody.self,
            from: Data(json.utf8)
        )
        let result = GeminiConnector.translateResponse(body)
        #expect(result.thinking == "Let me check.")
        #expect(result.assistantText == "Calling weather tool.")
        #expect(result.toolCalls.count == 1)
        #expect(result.toolCalls.first?.name == "get_weather")
        #expect(result.toolCalls.first?.argumentsJSON == #"{"city":"Tokyo"}"#)
        #expect(result.usage?.inputTokens == 100)
        #expect(result.usage?.outputTokens == 25)
        #expect(result.usage?.cacheReadTokens == 40)
        #expect(result.usage?.reasoningTokens == 12)
    }

    @Test("GeminiConnector honors custom baseURL for modelsURL")
    func customEndpointModelsURL() async throws {
        let connector = try GeminiConnector(
            apiKey: "test-key",
            endpoint: "https://proxy.example.com/gemini",
            backend: .custom(baseURL: "https://proxy.example.com/gemini")
        )
        let url = await connector.modelsURL
        #expect(url.absoluteString == "https://proxy.example.com/gemini/v1beta/models")
    }
}
