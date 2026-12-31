#if canImport(Network)
import Foundation
import MCP
import NIOConcurrencyHelpers
import Network
import Testing

@testable import KeepTalkingSDK

struct MCPSignInTests {
    @Test("callers that meet the same 401 share one sign-in")
    func sharedSignIn() async throws {
        let server = try await SignInServer.start()
        defer { server.stop() }
        let authorizer = CountingAuthorizer(outcome: .granted)
        let (manager, action) = try await makeManager(server: server, authorizer: authorizer)

        async let first = manager.listActionToolNames(action: action)
        async let second = manager.listActionTools(action: action)

        #expect(try await first == ["ping"])
        #expect(try await second.map(\.name) == ["ping"])
        #expect(authorizer.signIns == 1)
    }

    @Test("cancelling the sign-in reports it and doesn't ask again")
    func cancelledSignIn() async throws {
        let server = try await SignInServer.start()
        defer { server.stop() }
        let authorizer = CountingAuthorizer(outcome: .cancelled)
        let (manager, action) = try await makeManager(server: server, authorizer: authorizer)

        await #expect {
            try await manager.listActionToolNames(action: action)
        } throws: { error in
            if case MCPManagerError.httpAuthCancelled = error { true } else { false }
        }
        #expect(authorizer.signIns == 1)
    }

    @Test("the sign-in check meets the challenge of a server that only refuses POST")
    func signInRequirementFollowsConnection() async throws {
        let server = try await SignInServer.start(challenging: .postOnly)
        defer { server.stop() }
        let manager = MCPManager(nodeConfig: KeepTalkingConfig(contextID: UUID(), node: UUID()))

        // The SDK refuses an authorisation server on plain HTTP, so reaching its discovery is as far as this can go.
        await #expect {
            try await manager.signInRequirement(url: server.url, headers: [:])
        } throws: { error in
            error.localizedDescription.contains("authorization server metadata")
        }
    }

    @Test("a server that accepts the headers needs no sign-in, and one that refuses them reports a failure")
    func signInRequirementWithHeaders() async throws {
        let server = try await SignInServer.start(challenging: .everything)
        defer { server.stop() }
        let manager = MCPManager(nodeConfig: KeepTalkingConfig(contextID: UUID(), node: UUID()))

        let accepted = try await manager.signInRequirement(
            url: server.url, headers: ["authorization": "Bearer token"])
        #expect(accepted == nil)

        await #expect(throws: (any Error).self) {
            try await manager.signInRequirement(url: server.url, headers: ["Authorization": "Bearer wrong"])
        }
    }

    @Test("a changed OAuth client ends the sign-in made with the old one")
    func changedClientForgetsSignIn() {
        let signedIn = KeepTalkingMCPCredentials(
            headers: ["X-Key": "value"],
            clientID: "client",
            clientSecret: "secret",
            accessToken: "access",
            refreshToken: "refresh"
        )

        var unchanged = signedIn
        unchanged.setClient(id: " client ", secret: "secret")
        #expect(unchanged == signedIn)

        var cleared = signedIn
        cleared.setClient(id: "", secret: "")
        #expect(cleared == KeepTalkingMCPCredentials(headers: ["X-Key": "value"]))
    }

    private func makeManager(
        server: SignInServer,
        authorizer: CountingAuthorizer
    ) async throws -> (MCPManager, KeepTalkingAction) {
        let node = UUID()
        let manager = MCPManager(nodeConfig: KeepTalkingConfig(contextID: UUID(), node: node))
        await manager.setAuthorizerProvider { _, _ in authorizer }
        let action = KeepTalkingAction(
            payload: .mcpBundle(
                KeepTalkingMCPBundle(
                    name: "Sign-in server",
                    indexDescription: "",
                    service: .http(url: server.url, payload: Data(), headers: [:], scope: nil)
                )
            ),
            remoteAuthorisable: true,
            blockingAuthorisation: false
        )
        action.id = UUID()
        action.$node.id = node
        return (manager, action)
    }
}

private final class CountingAuthorizer: HTTPClientAuthorizer {
    enum Outcome { case granted, cancelled }

    private struct State {
        var signIns = 0
        var token: String?
    }

    private let outcome: Outcome
    private let state = NIOLockedValueBox(State())

    init(outcome: Outcome) { self.outcome = outcome }

    var signIns: Int { state.withLockedValue(\.signIns) }
    var maxAuthorizationAttempts: Int { 3 }

    func validateEndpointSecurity(for endpoint: URL) throws {}

    func authorizationHeader(for endpoint: URL) -> String? {
        state.withLockedValue(\.token).map { "Bearer \($0)" }
    }

    func handleChallenge(
        statusCode: Int,
        headers: [String: String],
        endpoint: URL,
        operationKey: String?,
        session: URLSession
    ) async throws -> Bool {
        state.withLockedValue { $0.signIns += 1 }
        try await Task.sleep(for: .milliseconds(200))
        guard outcome == .granted else { throw MCPManagerError.httpAuthCancelled(UUID()) }
        state.withLockedValue { $0.token = "token" }
        return true
    }
}

private final class SignInServer: Sendable {
    enum Challenge { case everything, postOnly }

    let url: URL
    private let listener: NWListener

    private init(listener: NWListener, port: NWEndpoint.Port) {
        self.listener = listener
        url = URL(string: "http://127.0.0.1:\(port.rawValue)/mcp")!
    }

    static func start(challenging challenge: Challenge = .everything) async throws -> SignInServer {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "sign-in-server")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            receive(on: connection, buffered: Data(), challenge: challenge)
        }
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        ready.resume()
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        ready.resume(throwing: error)
                    default: break
                }
            }
            listener.start(queue: queue)
        }
        return SignInServer(listener: listener, port: try #require(listener.port))
    }

    func stop() { listener.cancel() }

    private static func receive(on connection: NWConnection, buffered: Data, challenge: Challenge) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            let received = buffered + (data ?? Data())
            if let response = response(to: received, challenge: challenge) {
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            } else if !isComplete, error == nil {
                receive(on: connection, buffered: received, challenge: challenge)
            }
        }
    }

    private static func response(to request: Data, challenge: Challenge) -> Data? {
        guard let split = request.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: request[..<split.lowerBound], as: UTF8.self).lowercased()
        let body = request[split.upperBound...]
        let length =
            head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        guard body.count >= length else { return nil }

        if challenge == .postOnly, head.hasPrefix("get") { return reply("405 Method Not Allowed") }
        guard head.contains("authorization: bearer token") else {
            return reply("401 Unauthorized", header: "WWW-Authenticate: Bearer\r\n")
        }
        guard head.hasPrefix("post"),
            let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return reply("405 Method Not Allowed") }
        guard let id = message["id"] else { return reply("202 Accepted") }

        let result: [String: Any] =
            switch message["method"] as? String {
                case "initialize":
                    [
                        "protocolVersion": "2025-06-18",
                        "capabilities": ["tools": [String: Any]()],
                        "serverInfo": ["name": "sign-in", "version": "1"],
                    ]
                default:
                    ["tools": [["name": "ping", "inputSchema": ["type": "object"]]]]
            }
        let payload = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        return reply("200 OK", header: "Content-Type: application/json\r\n", body: payload ?? Data())
    }

    private static func reply(_ status: String, header: String = "", body: Data = Data()) -> Data {
        Data("HTTP/1.1 \(status)\r\n\(header)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }
}
#endif
