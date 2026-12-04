import Foundation
import Testing

@testable import KeepTalkingSDK

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite(.serialized)
struct PassKVServiceTests {
    @Test("deregister removes node and stale pair keys from PassKeyValue")
    func deregisterNodeIDRemovesOwnedNodeAndStaleKeys() async throws {
        let node = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let other = "00000000-0000-0000-0000-000000000002"
        let third = "00000000-0000-0000-0000-000000000003"
        let nodeID = node.uuidString.lowercased()

        let recorder = PassKVRequestRecorder()
        await recorder.setListResponse([
            ["key": "ktOwnedNodes", "value": "[\"\(nodeID)\",\"\(other)\"]"],
            ["key": "ktNode-\(nodeID)", "value": #"{"name":"node","purposes":[]}"#],
            ["key": "ktPair-\(nodeID):\(other)", "value": "node-to-other"],
            ["key": "ktPair-\(other):\(nodeID)", "value": "other-to-node"],
            ["key": "ktPair-\(other):\(third)", "value": "other-to-third"],
        ])

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PassKVURLProtocol.self]
        PassKVURLProtocol.recorder = recorder

        let service = KeepTalkingPassKVService(
            baseURL: try #require(URL(string: "https://passkv.test")),
            session: URLSession(configuration: config)
        )

        try await service.deregisterNodeID(node)

        let requests = await recorder.requests
        #expect(requests.map(\.method) == ["GET", "POST", "DELETE", "DELETE", "DELETE"])
        #expect(
            requests.map(\.path) == [
                "/api/kv",
                "/api/kv/ktOwnedNodes",
                "/api/kv/ktNode-\(nodeID)",
                "/api/kv/ktPair-\(nodeID):\(other)",
                "/api/kv/ktPair-\(other):\(nodeID)",
            ])
        #expect(requests[1].storedOwnedNodes == [other])
    }

    @Test("storing what the account already holds writes nothing")
    func unchangedSyncWritesNothing() async throws {
        let (service, recorder) = try await Self.service(listing: Self.syncedAccount)
        try await service.storeNodeMetadata(
            nodeID: Self.node, name: "node", purposes: [], publicKey: "node-to-other", trustedNodeID: Self.other)
        let sent = await recorder.requests.map { "\($0.method) \($0.path)" }
        #expect(sent == ["GET /api/kv"])
    }

    @Test("only the keys whose value changed are written")
    func changedKeysAreWritten() async throws {
        let (service, recorder) = try await Self.service(listing: Self.syncedAccount)
        try await service.storeNodeMetadata(
            nodeID: Self.node, name: "node", purposes: [], publicKey: "rotated", trustedNodeID: Self.other)
        try await service.storeNodeMetadata(nodeID: Self.third, name: "third", purposes: [])

        let requests = await recorder.requests
        #expect(requests.map(\.method) == ["GET", "POST", "GET", "POST", "POST"])
        #expect(
            requests.map(\.path) == [
                "/api/kv", "/api/kv/ktPair-\(Self.node):\(Self.other)",
                "/api/kv", "/api/kv/ktOwnedNodes", "/api/kv/ktNode-\(Self.third)",
            ])
        #expect(requests[3].storedOwnedNodes == [Self.node, Self.other, Self.third])
    }

    @Test("corrupt ktOwnedNodes throws invalidStoredValue without overwriting")
    func rejectsCorruptOwnedNodes() async throws {
        let (service, recorder) = try await Self.service(listing: [
            ["key": "ktOwnedNodes", "value": "{corrupt-json"]
        ])

        await #expect(throws: KeepTalkingKVServiceError.invalidStoredValue) {
            try await service.storeNodeMetadata(
                nodeID: Self.node,
                name: "node",
                purposes: []
            )
        }
        let sent = await recorder.requests.map(\.method)
        #expect(sent == ["GET"])
    }

    private static let node = "00000000-0000-0000-0000-000000000001"
    private static let other = "00000000-0000-0000-0000-000000000002"
    private static let third = "00000000-0000-0000-0000-000000000003"

    private static let syncedAccount: [[String: String]] = [
        ["key": "ktOwnedNodes", "value": "[\"\(node)\",\"\(other)\"]"],
        ["key": "ktNode-\(node)", "value": #"{"name":"node","purposes":[]}"#],
        ["key": "ktNode-\(other)", "value": #"{"name":"other","purposes":[]}"#],
        ["key": "ktPair-\(node):\(other)", "value": "node-to-other"],
        ["key": "ktPair-\(other):\(node)", "value": "other-to-node"],
    ]

    private static func service(listing: [[String: String]]) async throws
        -> (KeepTalkingPassKVService, PassKVRequestRecorder)
    {
        let recorder = PassKVRequestRecorder()
        await recorder.setListResponse(listing)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PassKVURLProtocol.self]
        PassKVURLProtocol.recorder = recorder
        let service = KeepTalkingPassKVService(
            baseURL: try #require(URL(string: "https://passkv.test")),
            session: URLSession(configuration: config)
        )
        return (service, recorder)
    }
}

private actor PassKVRequestRecorder {
    private(set) var requests: [RecordedPassKVRequest] = []
    private var listResponse: [[String: String]] = []

    func setListResponse(_ response: [[String: String]]) {
        listResponse = response
    }

    func response(for request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let method = request.httpMethod ?? "GET"
        let url = try #require(request.url)
        requests.append(
            RecordedPassKVRequest(
                method: method,
                path: url.path,
                body: Self.bodyData(from: request)
            )
        )

        let status = method == "POST" ? 201 : 200
        let payload: [String: Any]
        if method == "GET" {
            payload = ["items": listResponse]
        } else if method == "POST" {
            payload = ["item": ["key": url.lastPathComponent, "value": "[]"]]
        } else {
            payload = ["deletedKey": url.lastPathComponent, "present": [:]]
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let response = try #require(
            HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            )
        )
        return (response, data)
    }

    private nonisolated static func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }

        stream.open()
        defer { stream.close() }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct RecordedPassKVRequest: Sendable {
    let method: String
    let path: String
    let body: Data?

    var storedOwnedNodes: [String]? {
        guard
            let body,
            let outer = try? JSONSerialization.jsonObject(with: body) as? [String: String],
            let value = outer["value"],
            let data = value.data(using: .utf8)
        else {
            return nil
        }
        return try? JSONDecoder().decode([String].self, from: data)
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class PassKVURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var recorder: PassKVRequestRecorder?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let loader = UncheckedSendableBox(value: self)
        Task {
            do {
                let recorder = try #require(Self.recorder)
                let (response, data) = try await recorder.response(for: loader.value.request)
                loader.value.client?.urlProtocol(loader.value, didReceive: response, cacheStoragePolicy: .notAllowed)
                loader.value.client?.urlProtocol(loader.value, didLoad: data)
                loader.value.client?.urlProtocolDidFinishLoading(loader.value)
            } catch {
                loader.value.client?.urlProtocol(loader.value, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}
