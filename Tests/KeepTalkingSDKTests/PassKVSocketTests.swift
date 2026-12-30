import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PassKVSocketTests {
    private typealias Socket = KeepTalkingPassKVSocket

    @Test("frames are the service's JSON")
    func frames() throws {
        func incoming(_ json: String) throws -> Socket.Incoming {
            try JSONDecoder().decode(Socket.Incoming.self, from: Data(json.utf8))
        }
        func outgoing(_ frame: Socket.Outgoing) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(frame), as: UTF8.self)
        }

        let message = try incoming(#"{"message":{"from":"a","payload":"online"}}"#)
        #expect(message == Socket.Incoming(message: Socket.Message(from: "a", payload: "online")))
        let changed = try incoming(#"{"changed":{"namespace":"shared","key":"ktOwnedNodes","digest":"abc"}}"#)
        #expect(
            changed == Socket.Incoming(changed: Socket.Changed(namespace: "shared", key: "ktOwnedNodes", digest: "abc"))
        )
        let deleted = try incoming(#"{"changed":{"namespace":"shared","key":"ktPair-a:b"}}"#)
        #expect(deleted.changed == Socket.Changed(namespace: "shared", key: "ktPair-a:b", digest: nil))

        #expect(try outgoing(Socket.Outgoing(payload: "online")) == #"{"payload":"online"}"#)
        #expect(try outgoing(Socket.Outgoing(to: "b", payload: "hello")) == #"{"payload":"hello","to":"b"}"#)
    }

    @Test("the socket address is the service's, with the device named")
    func address() throws {
        let secure = Socket.url(baseURL: try #require(URL(string: "https://passkv.test")), device: "node-1")
        #expect(secure?.absoluteString == "wss://passkv.test/api/socket?device=node-1")
        let local = Socket.url(baseURL: try #require(URL(string: "http://127.0.0.1:8080/")), device: "a")
        #expect(local?.absoluteString == "ws://127.0.0.1:8080/api/socket?device=a")
        #expect(Socket.url(baseURL: try #require(URL(string: "ftp://passkv.test")), device: "a") == nil)
    }

    @Test("what a failure leads to, and how long the wait is")
    func failures() {
        typealias Failure = KeepTalkingPassKVSocketError
        #expect(Socket.next(after: Failure.refused(status: 401)) == .ended)
        #expect(Socket.next(after: Failure.refused(status: 403)) == .ended)
        #expect(Socket.next(after: Failure.closed(code: 4001)) == .ended)
        #expect(Socket.next(after: Failure.refused(status: 404)) == .parked)
        #expect(Socket.next(after: Failure.closed(code: 4000)) == .parked)
        #expect(Socket.next(after: Failure.refused(status: 429)) == .retry)
        #expect(Socket.next(after: Failure.closed(code: 1008)) == .retry)
        #expect(Socket.next(after: URLError(.networkConnectionLost)) == .retry)
        #expect((1...7).map { Socket.wait(after: $0) } == [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
    }

    @Test("every connection is announced, and frames arrive in order")
    func connects() async throws {
        let service = MemoryService()
        let socket = service.socket()
        let events = AsyncInbox(socket.events)
        socket.resume()
        #expect(await events.next() == .connected)

        let stream = try #require(service.streams.first)
        stream.push(#"{"changed":{"namespace":"shared","key":"ktOwnedNodes","digest":"d"}}"#)
        stream.push("not a frame")
        stream.push(#"{"message":{"from":"b","payload":"online"}}"#)
        #expect(await events.next() == .changed(Socket.Changed(namespace: "shared", key: "ktOwnedNodes", digest: "d")))
        #expect(await events.next() == .message(Socket.Message(from: "b", payload: "online")))

        stream.drop(URLError(.networkConnectionLost))
        #expect(await events.next() == .connected)
        #expect(service.attempts == 2)
        #expect(service.waits == [.seconds(1)])
        socket.stop()
    }

    @Test("the wait grows after each drop and starts over once a connection has lasted")
    func backsOff() async throws {
        let service = MemoryService(script: [.drop, .drop, .drop])
        let socket = service.socket()
        let events = AsyncInbox(socket.events)
        socket.resume()
        for _ in 0..<4 { #expect(await events.next() == .connected) }
        #expect(service.waits == [.seconds(1), .seconds(2), .seconds(4)])

        service.advance(by: .seconds(31))
        try #require(service.streams.last).drop(URLError(.networkConnectionLost))
        #expect(await events.next() == .connected)
        #expect(service.waits == [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
        socket.stop()
    }

    @Test("a refused session ends the socket for good", arguments: [401, 403])
    func refused(status: Int) async {
        let service = MemoryService(script: [.refuse(status)])
        let socket = service.socket()
        var seen: [Socket.Event] = []
        socket.resume()
        for await event in socket.events { seen.append(event) }
        socket.resume()

        #expect(seen == [.ended])
        #expect(service.attempts == 1)
        #expect(service.waits.isEmpty)
    }

    @Test("a close that says access ended is not retried")
    func accessEnded() async throws {
        let service = MemoryService()
        let socket = service.socket()
        var seen: [Socket.Event] = []
        socket.resume()
        for await event in socket.events {
            seen.append(event)
            if event == .connected {
                try #require(service.streams.first).drop(KeepTalkingPassKVSocketError.closed(code: 4001))
            }
        }

        #expect(seen == [.connected, .ended])
        #expect(service.attempts == 1)
        #expect(service.waits.isEmpty)
    }

    @Test("a replaced socket waits to be resumed")
    func replaced() async throws {
        let service = MemoryService()
        let socket = service.socket()
        let events = AsyncInbox(socket.events)
        socket.resume()
        #expect(await events.next() == .connected)

        let stream = try #require(service.streams.first)
        var closed = stream.closed.makeAsyncIterator()
        stream.drop(KeepTalkingPassKVSocketError.closed(code: 4000))
        _ = await closed.next()
        #expect(service.attempts == 1)

        socket.resume()
        #expect(await events.next() == .connected)
        #expect(service.attempts == 2)
        #expect(service.waits.isEmpty)
        socket.stop()
    }

    @Test("a service without the socket is asked again only when resumed")
    func missingRoute() async {
        let service = MemoryService(script: [.refuse(404)])
        let socket = service.socket()
        let events = AsyncInbox(socket.events)
        var attempted = service.attempted.makeAsyncIterator()
        socket.resume()
        _ = await attempted.next()

        socket.resume()
        #expect(await events.next() == .connected)
        #expect(service.attempts == 2)
        #expect(service.waits.isEmpty)
        socket.stop()
    }

    @Test("resuming a live connection checks it, and a dead one is replaced")
    func probes() async throws {
        let service = MemoryService()
        let socket = service.socket()
        let events = AsyncInbox(socket.events)
        socket.resume()
        #expect(await events.next() == .connected)

        let stream = try #require(service.streams.first)
        var pinged = stream.pinged.makeAsyncIterator()
        socket.resume()
        _ = await pinged.next()
        #expect(service.attempts == 1)

        stream.stopAnswering()
        socket.resume()
        #expect(await events.next() == .connected)
        #expect(service.attempts == 2)
        #expect(service.waits == [.seconds(1)])
        socket.stop()
    }

    @Test("a message goes to one device or to every other")
    func sends() async throws {
        let service = MemoryService()
        let socket = service.socket()
        let events = AsyncInbox(socket.events)
        await #expect(throws: KeepTalkingPassKVSocketError.notConnected) {
            try await socket.send("online")
        }
        socket.resume()
        #expect(await events.next() == .connected)

        try await socket.send("online")
        try await socket.send("hello", to: "b")
        let sent = try #require(service.streams.first).sent.map {
            try JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        }
        #expect(sent == [["payload": "online"], ["payload": "hello", "to": "b"]])
        socket.stop()
    }

    @Test("stopping ends the events without saying access ended")
    func stops() async {
        let service = MemoryService()
        let socket = service.socket()
        var seen: [Socket.Event] = []
        socket.resume()
        for await event in socket.events {
            seen.append(event)
            socket.stop()
        }
        socket.resume()

        #expect(seen == [.connected])
        #expect(service.attempts == 1)
    }
}

private final class MemoryService: Sendable {
    enum Step {
        case accept
        case drop
        case refuse(Int)
    }

    private struct State {
        var script: [Step]
        var attempts = 0
        var streams: [MemoryStream] = []
        var waits: [Duration] = []
        var now = ContinuousClock.now
    }

    let attempted: AsyncStream<Void>
    private let attemptSink: AsyncStream<Void>.Continuation
    private let state: NIOLockedValueBox<State>

    init(script: [Step] = []) {
        state = NIOLockedValueBox(State(script: script))
        (attempted, attemptSink) = AsyncStream<Void>.makeStream()
    }

    var attempts: Int { state.withLockedValue { $0.attempts } }
    var streams: [MemoryStream] { state.withLockedValue { $0.streams } }
    var waits: [Duration] { state.withLockedValue { $0.waits } }

    func advance(by duration: Duration) {
        state.withLockedValue { $0.now = $0.now.advanced(by: duration) }
    }

    func socket() -> KeepTalkingPassKVSocket {
        KeepTalkingPassKVSocket(
            open: { try self.open() },
            sleep: { duration in self.state.withLockedValue { $0.waits.append(duration) } },
            now: { self.state.withLockedValue { $0.now } },
            jitter: { 1 }
        )
    }

    private func open() throws -> any KeepTalkingPassKVSocketStream {
        let stream = MemoryStream()
        let step = state.withLockedValue { state -> Step in
            let step = state.attempts < state.script.count ? state.script[state.attempts] : .accept
            state.attempts += 1
            if case .refuse = step { return step }
            state.streams.append(stream)
            return step
        }
        attemptSink.yield()
        switch step {
            case .accept:
                return stream
            case .drop:
                stream.drop(URLError(.networkConnectionLost))
                return stream
            case .refuse(let status):
                throw KeepTalkingPassKVSocketError.refused(status: status)
        }
    }
}

private final class MemoryStream: KeepTalkingPassKVSocketStream {
    private struct State {
        var sent: [String] = []
        var answers = true
    }

    let pinged: AsyncStream<Void>
    let closed: AsyncStream<Void>
    private let frames: AsyncThrowingStream<String, any Error>
    private let feed: AsyncThrowingStream<String, any Error>.Continuation
    private let pingSink: AsyncStream<Void>.Continuation
    private let closeSink: AsyncStream<Void>.Continuation
    private let state = NIOLockedValueBox(State())

    init() {
        (frames, feed) = AsyncThrowingStream<String, any Error>.makeStream()
        (pinged, pingSink) = AsyncStream<Void>.makeStream()
        (closed, closeSink) = AsyncStream<Void>.makeStream()
    }

    var sent: [String] { state.withLockedValue { $0.sent } }

    func push(_ frame: String) {
        feed.yield(frame)
    }

    func drop(_ error: any Error) {
        feed.finish(throwing: error)
    }

    func stopAnswering() {
        state.withLockedValue { $0.answers = false }
    }

    func receive() async throws -> String {
        var iterator = frames.makeAsyncIterator()
        guard let frame = try await iterator.next() else {
            throw KeepTalkingPassKVSocketError.closed(code: 1000)
        }
        return frame
    }

    func send(_ text: String) async throws {
        state.withLockedValue { $0.sent.append(text) }
    }

    func ping() async throws {
        pingSink.yield()
        guard state.withLockedValue({ $0.answers }) else { throw URLError(.timedOut) }
    }

    func close() {
        feed.finish(throwing: CancellationError())
        closeSink.yield()
    }
}
