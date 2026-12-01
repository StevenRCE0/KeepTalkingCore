import AIProxy
import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared `/v1/models` URL construction and HTTP listing for `OpenAIConnector`
/// and `AnthropicConnector`.
enum ConnectorModelListSupport {
    private struct ModelItem: Decodable { let id: String }
    private struct ModelList: Decodable { let data: [ModelItem] }
    private struct APIErrorDetail: Decodable { let message: String }
    private struct APIErrorWrapper: Decodable { let error: APIErrorDetail }

    static func modelsURL(from endpointURL: URL) -> URL {
        if endpointURL.pathComponents.contains("v1") {
            return endpointURL.appendingPathComponent("models")
        }
        return endpointURL.appendingPathComponent("v1/models")
    }

    static func listModels(url: URL, headers: [String: String]) async throws -> [String] {
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIProxyError.unsuccessfulRequest(
                statusCode: 0,
                responseBody: "Invalid HTTP response."
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            let message =
                (try? JSONDecoder().decode(APIErrorWrapper.self, from: data))
                .map(\.error.message)
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw AIProxyError.unsuccessfulRequest(
                statusCode: http.statusCode,
                responseBody: message
            )
        }
        let result = try JSONDecoder().decode(ModelList.self, from: data)
        return result.data.map(\.id).sorted()
    }
}
