#if canImport(Darwin) && canImport(Network)
import Crypto
import Foundation
import NIOConcurrencyHelpers
import Network
import Testing

@testable import KeepTalkingSDK

@Suite(.timeLimit(.minutes(1)))
struct PassKVSocketURLSessionTests {
    private typealias Socket = KeepTalkingPassKVSocket
    private static let cookie = "passkv_session=secret"

    @Test("the upgrade names the device, carries the session cookie and claims no origin")
    func upgrade() async throws {
        let service = try await SocketService()
        let stream = try await Socket.WebSocket.open(url: service.url(device: "node-1"), cookie: Self.cookie)
        defer { stream.close() }

        let request = try #require(service.requests.first)
        #expect(request.target == "/api/socket?device=node-1")
        #expect(request.headers["cookie"] == Self.cookie)
        #expect(request.headers["origin"] == nil)
        #expect(request.headers["upgrade"]?.lowercased() == "websocket")
        #expect(request.headers["connection"]?.lowercased().contains("upgrade") == true)
    }

    @Test("text frames go both ways, and a ping is answered")
    func frames() async throws {
        let service = try await SocketService()
        let stream = try await Socket.WebSocket.open(url: service.url(device: "a"), cookie: Self.cookie)
        defer { stream.close() }

        service.push(#"{"message":{"from":"b","payload":"online"}}"#)
        #expect(try await stream.receive() == #"{"message":{"from":"b","payload":"online"}}"#)

        var received = service.received.makeAsyncIterator()
        try await stream.send(#"{"payload":"online"}"#)
        #expect(await received.next() == #"{"payload":"online"}"#)

        // URLSession can leave a pong unread while nothing waits to receive.
        async let next = stream.receive()
        try await stream.ping()
        service.push("after the pong")
        #expect(try await next == "after the pong")
    }

    @Test("a close says why", arguments: [4000, 4001, 1008])
    func closes(code: Int) async throws {
        let service = try await SocketService()
        let stream = try await Socket.WebSocket.open(url: service.url(device: "a"), cookie: Self.cookie)
        defer { stream.close() }

        service.close(with: UInt16(code))
        await #expect(throws: KeepTalkingPassKVSocketError.closed(code: code)) {
            _ = try await stream.receive()
        }
    }

    @Test("a refused upgrade says with which status", arguments: [401, 403, 404, 429])
    func refusals(status: Int) async throws {
        let service = try await SocketService(answer: .refuse(status))
        await #expect(throws: KeepTalkingPassKVSocketError.refused(status: status)) {
            _ = try await Socket.WebSocket.open(url: service.url(device: "a"), cookie: Self.cookie)
        }
    }

    @Test("a redirect is refused, so the cookie reaches no other host")
    func redirect() async throws {
        let elsewhere = try await SocketService()
        let service = try await SocketService(answer: .redirect(to: elsewhere.address))
        await #expect(throws: KeepTalkingPassKVSocketError.refused(status: 307)) {
            _ = try await Socket.WebSocket.open(url: service.url(device: "a"), cookie: Self.cookie)
        }
        #expect(service.requests.count == 1)
        #expect(elsewhere.requests.isEmpty)
    }

    @Test("the socket reports what the service sends until its access ends")
    func servesUntilAccessEnds() async throws {
        let service = try await SocketService()
        let socket = Socket(url: try service.url(device: "a"), cookie: Self.cookie)
        var seen: [Socket.Event] = []
        socket.resume()
        for await event in socket.events {
            seen.append(event)
            if event == .connected {
                service.push(#"{"changed":{"namespace":"shared","key":"ktOwnedNodes","digest":"d"}}"#)
                service.close(with: 4001)
            }
        }

        #expect(seen == [.connected, .changed(.init(namespace: "shared", key: "ktOwnedNodes", digest: "d")), .ended])
        #expect(service.requests.count == 1)
    }

    @Test("a service that no longer knows the session ends the socket")
    func signedOut() async throws {
        let service = try await SocketService(answer: .refuse(401))
        let socket = Socket(url: try service.url(device: "a"), cookie: Self.cookie)
        var seen: [Socket.Event] = []
        socket.resume()
        for await event in socket.events { seen.append(event) }

        #expect(seen == [.ended])
        #expect(service.requests.count == 1)
    }
}

private final class SocketService: Sendable {
    enum Answer: Sendable {
        case accept
        case refuse(Int)
        case redirect(to: String)
    }

    struct Request: Sendable {
        let target: String
        let headers: [String: String]
    }

    private struct State {
        var requests: [Request] = []
        var open: [NWConnection] = []
    }

    let received: AsyncStream<String>
    private let listener: NWListener
    private let state = NIOLockedValueBox(State())

    var address: String { "127.0.0.1:\(listener.port?.rawValue ?? 0)" }
    var requests: [Request] { state.withLockedValue { $0.requests } }

    init(answer: Answer = .accept) async throws {
        let (received, texts) = AsyncStream<String>.makeStream()
        self.received = received
        let listener = try NWListener(using: .tcp)
        self.listener = listener
        let state = state
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.read(from: connection, buffered: Data()) { head, rest in
                let request = Self.request(in: head)
                state.withLockedValue { $0.requests.append(request) }
                switch answer {
                    case .accept:
                        let key = Data(((request.headers["sec-websocket-key"] ?? "") + Self.guid).utf8)
                        let accept = Data(Insecure.SHA1.hash(data: key)).base64EncodedString()
                        state.withLockedValue { $0.open.append(connection) }
                        Self.write(
                            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                                + "Sec-WebSocket-Accept: \(accept)\r\n\r\n", to: connection)
                        Self.frames(from: connection, buffered: rest, texts: texts)
                    case .refuse(let status):
                        Self.write(
                            "HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            to: connection, closing: true)
                    case .redirect(let address):
                        Self.write(
                            "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://\(address)\(request.target)\r\n"
                                + "Content-Length: 0\r\nConnection: close\r\n\r\n", to: connection, closing: true)
                }
            }
        }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: .global())
        }
    }

    deinit {
        state.withLockedValue { $0.open }.forEach { $0.cancel() }
        listener.cancel()
    }

    func url(device: String) throws -> URL {
        let baseURL = try #require(URL(string: "http://\(address)"))
        return try #require(Socket.url(baseURL: baseURL, device: device))
    }

    func push(_ text: String) {
        send(opcode: 0x1, payload: Data(text.utf8))
    }

    func close(with code: UInt16) {
        send(opcode: 0x8, payload: Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
    }

    private typealias Socket = KeepTalkingPassKVSocket
    private static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    private func send(opcode: UInt8, payload: Data) {
        for connection in state.withLockedValue({ $0.open }) {
            connection.send(content: Self.frame(opcode: opcode, payload: payload), completion: .idempotent)
        }
    }

    private static func frame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else {
            frame.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        }
        return frame + payload
    }

    private static func request(in head: Data) -> Request {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        return Request(target: target, headers: headers)
    }

    private static func write(_ response: String, to connection: NWConnection, closing: Bool = false) {
        connection.send(
            content: Data(response.utf8),
            completion: .contentProcessed { _ in if closing { connection.cancel() } })
    }

    private static func read(
        from connection: NWConnection,
        buffered: Data,
        then answer: @escaping @Sendable (_ head: Data, _ rest: Data) -> Void
    ) {
        if let end = buffered.range(of: Data("\r\n\r\n".utf8)) {
            return answer(buffered[..<end.lowerBound], Data(buffered[end.upperBound...]))
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
            guard let data, error == nil else { return }
            read(from: connection, buffered: buffered + data, then: answer)
        }
    }

    private static func frames(
        from connection: NWConnection,
        buffered: Data,
        texts: AsyncStream<String>.Continuation
    ) {
        var buffer = [UInt8](buffered)
        while buffer.count >= 6 {
            var length = Int(buffer[1] & 0x7F)
            var header = 2
            if length == 126 {
                guard buffer.count >= 8 else { break }
                length = Int(buffer[2]) << 8 | Int(buffer[3])
                header = 4
            }
            guard buffer.count >= header + 4 + length else { break }
            let mask = buffer[header..<header + 4]
            let payload = buffer[(header + 4)..<(header + 4 + length)].enumerated().map { index, byte in
                byte ^ mask[mask.startIndex + index % 4]
            }
            switch buffer[0] & 0x0F {
                case 0x1: texts.yield(String(decoding: payload, as: UTF8.self))
                case 0x8: return connection.cancel()
                case 0x9: connection.send(content: frame(opcode: 0xA, payload: Data(payload)), completion: .idempotent)
                default: break
            }
            buffer.removeFirst(header + 4 + length)
        }
        let rest = Data(buffer)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
            guard let data, error == nil else { return }
            frames(from: connection, buffered: rest + data, texts: texts)
        }
    }
}
#endif
