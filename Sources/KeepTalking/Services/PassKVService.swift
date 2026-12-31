import Crypto
import Foundation
import NIOConcurrencyHelpers

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum KeepTalkingKVServiceError: Error {
    case invalidResponsePayload
    case invalidStoredValue
}

public struct KeepTalkingOwnedNodeRegistry: Sendable {
    public let nodeIDs: [UUID]
    public let publicKeys: [UUID: String]
}

public final class KeepTalkingPassKVService: KeepTalkingKVService, Sendable {
    private enum KVDocumentKey {
        static let namespace = "shared"
        static let ownedNodes = "ktOwnedNodes"

        enum Prefix: String {
            case node = "ktNode-"
            case publicKey = "ktKey-"
            /// What builds before `ktKey-` wrote for each pair of devices.
            case pair = "ktPair-"
        }
    }

    private struct NodeMetadata: Codable, Equatable, Sendable {
        let name: String
        let purposes: [String]
    }

    // PassKeyValue API shapes from PassKeyValue/README.md.
    private struct KVEntry: Codable {
        let key: String
        let value: String
    }

    private struct KVListResponse: Codable {
        let items: [KVEntry]
    }

    private struct KVUpsertRequest: Codable {
        let value: String
    }

    private struct KVUpsertResponse: Codable {
        let item: KVEntry
    }

    private struct KVDocument: Sendable {
        var ktOwnedNodes: [String]
        var nodeRecords: [String: NodeMetadata]
        var stored: [String: String] = [:]

        init(
            ktOwnedNodes: [String] = [],
            nodeRecords: [String: NodeMetadata] = [:]
        ) {
            self.ktOwnedNodes = ktOwnedNodes
            self.nodeRecords = nodeRecords
        }
    }

    private let baseURL: URL
    private let kvPath: String
    private let session: URLSession
    private let defaultNodeName: String?
    private let defaultNodePurposes: [String]
    private let digests = NIOLockedValueBox<[String: String]>([:])

    public init(
        baseURL: URL,
        kvPath: String = "/api/kv",
        defaultNodeName: String? = nil,
        defaultNodePurposes: [String] = [],
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.kvPath = kvPath
        self.defaultNodeName = defaultNodeName
        self.defaultNodePurposes = defaultNodePurposes
        self.session = session
    }

    // Backward-compatible initializer label.
    public convenience init(
        baseURL: URL,
        nodesPath: String,
        defaultNodeName: String? = nil,
        defaultNodePurposes: [String] = [],
        session: URLSession = .shared
    ) {
        self.init(
            baseURL: baseURL,
            kvPath: nodesPath,
            defaultNodeName: defaultNodeName,
            defaultNodePurposes: defaultNodePurposes,
            session: session
        )
    }

    public func storeNodeID(_ node: UUID) async throws {
        let nodeID = normalizedNodeID(node.uuidString)
        let name = normalizedName(defaultNodeName) ?? nodeID
        try await storeNodeMetadata(
            nodeID: nodeID,
            name: name,
            purposes: defaultNodePurposes
        )
    }

    public func loadNodeIDs() async throws -> [UUID] {
        let document = try await fetchDocument()
        return document.ktOwnedNodes.compactMap { UUID(uuidString: $0) }
    }

    public func deregisterNodeID(_ node: UUID) async throws {
        let nodeID = normalizedNodeID(node.uuidString)
        var document = try await fetchDocument()

        document.ktOwnedNodes.removeAll { $0 == nodeID }
        try await saveOwnedNodes(document)

        try await deleteValue(forKey: nodeRecordKey(nodeID: nodeID))
        for key in document.stored.keys.sorted()
        where key == publicKeyKey(nodeID: nodeID)
            || (key.hasPrefix(KVDocumentKey.Prefix.pair.rawValue) && key.contains(nodeID))
        {
            try await deleteValue(forKey: key)
        }
    }

    public func loadOwnedNodeRegistry() async throws -> KeepTalkingOwnedNodeRegistry {
        let document = try await fetchDocument()
        digests.withLockedValue { digests in
            digests = document.stored.filter { Self.isOwnedNodeKey($0.key) }.mapValues(Self.digest(of:))
        }

        return KeepTalkingOwnedNodeRegistry(
            nodeIDs: document.ktOwnedNodes.compactMap { UUID(uuidString: $0) },
            publicKeys: document.stored.reduce(into: [:]) { publicKeys, item in
                let prefix = KVDocumentKey.Prefix.publicKey.rawValue
                guard item.key.hasPrefix(prefix), let node = UUID(uuidString: String(item.key.dropFirst(prefix.count)))
                else { return }
                publicKeys[node] = item.value
            }
        )
    }

    public func storePublicKey(_ publicKey: String, of node: UUID) async throws {
        try await upsertValue(publicKey, forKey: publicKeyKey(nodeID: normalizedNodeID(node.uuidString)))
    }

    public func changesOwnedNodes(_ change: KeepTalkingPassKVSocket.Changed) -> Bool {
        guard change.namespace == KVDocumentKey.namespace, Self.isOwnedNodeKey(change.key) else { return false }

        return digests.withLockedValue { $0[change.key] } != change.digest
    }

    static func digest(of value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func isOwnedNodeKey(_ key: String) -> Bool {
        key == KVDocumentKey.ownedNodes || key.hasPrefix(KVDocumentKey.Prefix.publicKey.rawValue)
    }

    @discardableResult
    private func remember(_ digest: String?, forKey key: String) -> String? {
        guard Self.isOwnedNodeKey(key) else { return nil }

        return digests.withLockedValue { digests in
            defer { digests[key] = digest }
            return digests[key]
        }
    }

    public func storeNodeMetadata(nodeID: String, name: String, purposes: [String]) async throws {
        let normalizedID = normalizedNodeID(nodeID)
        guard !normalizedID.isEmpty else { return }

        var document = try await fetchDocument()
        if !document.ktOwnedNodes.contains(normalizedID) {
            document.ktOwnedNodes.append(normalizedID)
        }

        document.nodeRecords[nodeRecordKey(nodeID: normalizedID)] =
            NodeMetadata(
                name: normalizedName(name) ?? normalizedID,
                purposes: purposes
            )

        try await saveDocument(document)
    }

    // Backwards-compat shim.
    public func storeNodeID(_ nodeID: String, for userID: String) async throws {
        try await storeNodeMetadata(
            nodeID: nodeID,
            name: normalizedName(userID) ?? normalizedNodeID(nodeID),
            purposes: defaultNodePurposes
        )
    }

    // Backwards-compat shim.
    public func loadNodeIDs(for userID: String) async throws -> [String] {
        _ = userID
        return try await fetchDocument().ktOwnedNodes
    }

    private func makeURL(path: String) -> URL {
        baseURL.appendingPathComponent(trimSlashes(path), isDirectory: false)
    }

    private func trimSlashes(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func normalizedName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func normalizedNodeID(_ nodeID: String) -> String {
        nodeID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func normalizeOwnedNodes(_ nodeIDs: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []

        for nodeID in nodeIDs {
            let cleaned = normalizedNodeID(nodeID)
            guard !cleaned.isEmpty else { continue }
            if seen.insert(cleaned).inserted {
                normalized.append(cleaned)
            }
        }

        return normalized
    }

    private func normalizeNodeRecords(
        _ nodeRecords: [String: NodeMetadata]
    ) -> [String: NodeMetadata] {
        var normalized: [String: NodeMetadata] = [:]
        for (key, metadata) in nodeRecords {
            guard let nodeID = nodeIDFromNodeRecordKey(key) else { continue }
            normalized[nodeRecordKey(nodeID: nodeID)] = NodeMetadata(
                name: normalizedName(metadata.name) ?? nodeID,
                purposes: metadata.purposes
            )
        }
        return normalized
    }

    private func nodeRecordKey(nodeID: String) -> String {
        "\(KVDocumentKey.Prefix.node.rawValue)\(nodeID)"
    }

    private func publicKeyKey(nodeID: String) -> String {
        "\(KVDocumentKey.Prefix.publicKey.rawValue)\(nodeID)"
    }

    private func nodeIDFromNodeRecordKey(_ key: String) -> String? {
        guard key.hasPrefix(KVDocumentKey.Prefix.node.rawValue) else {
            return nil
        }
        let rawID = String(
            key.dropFirst(KVDocumentKey.Prefix.node.rawValue.count)
        )
        let nodeID = normalizedNodeID(rawID)
        return nodeID.isEmpty ? nil : nodeID
    }

    private func makeKVCollectionURL() -> URL {
        makeURL(path: trimSlashes(kvPath))
    }

    private func makeKVEntryURL(key: String) throws -> URL {
        guard let normalizedKey = normalizedName(key) else {
            throw KeepTalkingKVServiceError.invalidStoredValue
        }
        return makeKVCollectionURL()
            .appendingPathComponent(normalizedKey, isDirectory: false)
    }

    private func fetchDocument() async throws -> KVDocument {
        var request = URLRequest(url: makeKVCollectionURL())
        request.httpMethod = "GET"

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        guard !data.isEmpty else {
            return KVDocument()
        }

        let list = try decodeResponse(KVListResponse.self, from: data)
        var document = KVDocument()

        let decoder = JSONDecoder()
        for item in list.items {
            document.stored[item.key] = item.value
            if item.key == KVDocumentKey.ownedNodes {
                do {
                    document.ktOwnedNodes = try decoder.decode(
                        [String].self,
                        from: Data(item.value.utf8)
                    )
                } catch {
                    throw KeepTalkingKVServiceError.invalidStoredValue
                }
                continue
            }

            if item.key.hasPrefix(KVDocumentKey.Prefix.node.rawValue) {
                do {
                    document.nodeRecords[item.key] = try decoder.decode(
                        NodeMetadata.self,
                        from: Data(item.value.utf8)
                    )
                } catch {
                    throw KeepTalkingKVServiceError.invalidStoredValue
                }
            }
        }

        document.ktOwnedNodes = normalizeOwnedNodes(document.ktOwnedNodes)
        document.nodeRecords = normalizeNodeRecords(document.nodeRecords)
        return document
    }

    private func saveDocument(_ document: KVDocument) async throws {
        try await saveOwnedNodes(document)

        let normalizedRecords = normalizeNodeRecords(document.nodeRecords)
        for (key, metadata) in normalizedRecords {
            try await saveIfChanged(metadata, forKey: key, in: document)
        }
    }

    private func saveOwnedNodes(_ document: KVDocument) async throws {
        try await saveIfChanged(
            normalizeOwnedNodes(document.ktOwnedNodes), forKey: KVDocumentKey.ownedNodes, in: document)
    }

    private func saveIfChanged<Value: Codable & Equatable>(
        _ value: Value, forKey key: String, in document: KVDocument
    ) async throws {
        if let stored = document.stored[key]?.data(using: .utf8),
            (try? JSONDecoder().decode(Value.self, from: stored)) == value
        {
            return
        }
        try await upsertValue(try encodeJSONString(value), forKey: key)
    }

    private func upsertValue(_ value: String, forKey key: String) async throws {
        var request = URLRequest(url: try makeKVEntryURL(key: key))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(KVUpsertRequest(value: value))

        let previous = remember(Self.digest(of: value), forKey: key)
        do {
            let (data, response) = try await session.data(for: request)
            try validateHTTP(response, expected: [200, 201])
            if !data.isEmpty {
                _ = try decodeResponse(KVUpsertResponse.self, from: data)
            }
        } catch {
            remember(previous, forKey: key)
            throw error
        }
    }

    private func deleteValue(forKey key: String) async throws {
        var request = URLRequest(url: try makeKVEntryURL(key: key))
        request.httpMethod = "DELETE"

        let previous = remember(nil, forKey: key)
        do {
            let (_, response) = try await session.data(for: request)
            try validateHTTP(response, expected: [200, 404])
        } catch {
            remember(previous, forKey: key)
            throw error
        }
    }

    private func encodeJSONString<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw KeepTalkingKVServiceError.invalidStoredValue
        }
        return json
    }

    private func decodeResponse<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if let response = try? JSONDecoder().decode(type, from: data) {
            return response
        }
        throw KeepTalkingKVServiceError.invalidResponsePayload
    }

    private func validateHTTP(_ response: URLResponse, expected: [Int]) throws {
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard expected.contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }
}

@available(*, deprecated, renamed: "KeepTalkingPassKVService")
public typealias KeepTalkingHTTPKVService = KeepTalkingPassKVService
