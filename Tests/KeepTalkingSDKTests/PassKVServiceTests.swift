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
        try await service.storeNodeMetadata(nodeID: Self.node, name: "node", purposes: [])
        _ = try await service.loadOwnedNodeRegistry()
        try await service.storePairPublicKey("node-to-other", from: try Self.id(Self.node), to: try Self.id(Self.other))
        let sent = await recorder.requests.map { "\($0.method) \($0.path)" }
        #expect(sent == ["GET /api/kv", "GET /api/kv"])
    }

    @Test("only the keys whose value changed are written")
    func changedKeysAreWritten() async throws {
        let (service, recorder) = try await Self.service(listing: Self.syncedAccount)
        _ = try await service.loadOwnedNodeRegistry()
        try await service.storePairPublicKey("rotated", from: try Self.id(Self.node), to: try Self.id(Self.other))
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

    @Test("joining the roster again writes nothing")
    func rejoiningWritesNothing() async throws {
        let (service, recorder) = try await Self.service(listing: [
            ["key": "ktOwnedNodes", "value": "[\"\(Self.node)\",\"\(Self.other)\"]"],
            ["key": "ktNode-\(Self.node)", "value": #"{"name":"\#(Self.node)","purposes":[]}"#],
        ])
        let node = try Self.id(Self.node)
        try await service.storeNodeID(node)
        try await service.storeNodeID(node)
        let sent = await recorder.requests.map { "\($0.method) \($0.path)" }
        #expect(sent == ["GET /api/kv", "GET /api/kv"])
    }

    @Test("the registry is one read of the roster and the pair keys")
    func registryIsOneRead() async throws {
        let (service, recorder) = try await Self.service(listing: Self.syncedAccount)
        let node = try Self.id(Self.node)
        let other = try Self.id(Self.other)
        let registry = try await service.loadOwnedNodeRegistry()

        #expect(registry.nodeIDs == [node, other])
        #expect(registry.pairPublicKeys.map(\.publicKey) == ["node-to-other", "other-to-node"])
        #expect(registry.pairPublicKeys.map(\.sourceNodeID) == [node, other])
        #expect(registry.pairPublicKeys.map(\.trustedNodeID) == [other, node])
        let sent = await recorder.requests.map { "\($0.method) \($0.path)" }
        #expect(sent == ["GET /api/kv"])
    }

    @Test("publishing a pair key writes that key alone, and only when it differs")
    func pairKeyAlone() async throws {
        let (service, recorder) = try await Self.service(listing: Self.syncedAccount)
        let node = try Self.id(Self.node)
        let other = try Self.id(Self.other)
        _ = try await service.loadOwnedNodeRegistry()

        try await service.storePairPublicKey("other-to-node", from: other, to: node)
        try await service.storePairPublicKey("rotated", from: node, to: other)
        try await service.storePairPublicKey("rotated", from: node, to: other)

        let sent = await recorder.requests.map { "\($0.method) \($0.path)" }
        #expect(sent == ["GET /api/kv", "POST /api/kv/ktPair-\(Self.node):\(Self.other)"])
    }

    @Test("an announced change is news unless this device read or wrote that value")
    func announcedChanges() async throws {
        let (service, _) = try await Self.service(listing: Self.syncedAccount)
        let roster = "[\"\(Self.node)\",\"\(Self.other)\"]"
        let outgoing = "ktPair-\(Self.node):\(Self.other)"
        let incoming = "ktPair-\(Self.other):\(Self.node)"
        func change(
            _ key: String, _ value: String?, namespace: String = "shared"
        ) -> KeepTalkingPassKVSocket.Changed {
            .init(namespace: namespace, key: key, digest: value.map(KeepTalkingPassKVService.digest(of:)))
        }

        #expect(service.changesOwnedNodes(change("ktOwnedNodes", roster)))
        _ = try await service.loadOwnedNodeRegistry()

        #expect(!service.changesOwnedNodes(change("ktOwnedNodes", roster)))
        #expect(service.changesOwnedNodes(change("ktOwnedNodes", "[\"\(Self.other)\"]")))
        #expect(service.changesOwnedNodes(change("ktOwnedNodes", nil)))
        #expect(!service.changesOwnedNodes(change(incoming, "other-to-node")))
        #expect(service.changesOwnedNodes(change(incoming, "rotated")))
        #expect(service.changesOwnedNodes(change(incoming, nil)))
        #expect(!service.changesOwnedNodes(change("ktPair-\(Self.third):\(Self.node)", nil)))
        #expect(!service.changesOwnedNodes(change("ktNode-\(Self.node)", "renamed")))
        #expect(!service.changesOwnedNodes(change("ktOwnedNodes", "[]", namespace: "https://service.example")))

        let node = try Self.id(Self.node)
        try await service.storePairPublicKey("rotated", from: node, to: try Self.id(Self.other))
        #expect(!service.changesOwnedNodes(change(outgoing, "rotated")))
        #expect(service.changesOwnedNodes(change(outgoing, "node-to-other")))

        try await service.deregisterNodeID(node)
        #expect(!service.changesOwnedNodes(change("ktOwnedNodes", "[\"\(Self.other)\"]")))
        #expect(!service.changesOwnedNodes(change(outgoing, nil)))
        #expect(!service.changesOwnedNodes(change(incoming, nil)))
    }

    @Test("a digest is the unpadded base64url SHA-256 of the value")
    func digests() {
        #expect(KeepTalkingPassKVService.digest(of: "") == "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU")
        #expect(KeepTalkingPassKVService.digest(of: "[]") == "T1PNoYwrqgwDVLtfmj7L5e0Sq02OEbqHPC8RFhICuUU")
        #expect(
            KeepTalkingPassKVService.digest(of: "node-to-other") == "LK1OmXmVcnkFgs_XunjDvWgZvwHydigfFyvxtKK8jAg")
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

    private static func id(_ text: String) throws -> UUID {
        try #require(UUID(uuidString: text))
    }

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
