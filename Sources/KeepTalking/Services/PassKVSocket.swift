import Foundation
import NIOConcurrencyHelpers

protocol KeepTalkingPassKVSocketStream: Sendable {
    func receive() async throws -> String
    func send(_ text: String) async throws
    func ping() async throws
    func close()
}

public enum KeepTalkingPassKVSocketError: Error, Equatable, Sendable {
    case refused(status: Int)
    case closed(code: Int)
    case notConnected
}

public final class KeepTalkingPassKVSocket: Sendable {
    public enum Event: Equatable, Sendable {
        case connected
        case changed(Changed)
        case message(Message)
        case ended
    }

    public struct Changed: Codable, Equatable, Sendable {
        public var namespace: String
        public var key: String
        public var digest: String?

        public init(namespace: String, key: String, digest: String?) {
            self.namespace = namespace
            self.key = key
            self.digest = digest
        }
    }

    public struct Message: Codable, Equatable, Sendable {
        public var from: String
        public var payload: String

        public init(from: String, payload: String) {
            self.from = from
            self.payload = payload
        }
    }

    struct Incoming: Codable, Equatable {
        var message: Message?
        var changed: Changed?
    }

    struct Outgoing: Codable, Equatable {
        var to: String?
        var payload: String
    }

    enum Next: Equatable {
        case ended
        case parked
        case retry
    }

    typealias Open = @Sendable () async throws -> any KeepTalkingPassKVSocketStream

    static let steady: Duration = .seconds(30)

    public let events: AsyncStream<Event>

    private let continuation: AsyncStream<Event>.Continuation
    private let open: Open
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let jitter: @Sendable () -> Double
    private let state = NIOLockedValueBox(State())

    private struct State {
        var loop: Task<Void, Never>?
        var wait: Task<Void, Never>?
        var stream: (any KeepTalkingPassKVSocketStream)?
        var failures = 0
        var nudged = false
        var finished = false
    }

    init(
        open: @escaping Open,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.75...1) }
    ) {
        let (events, continuation) = AsyncStream<Event>.makeStream()
        self.events = events
        self.continuation = continuation
        self.open = open
        self.sleep = sleep
        self.now = now
        self.jitter = jitter
    }

    public static func url(baseURL: URL, device: String) -> URL? {
        guard
            var components = URLComponents(
                url: baseURL.appendingPathComponent("api/socket", isDirectory: false),
                resolvingAgainstBaseURL: false
            )
        else { return nil }
        switch components.scheme?.lowercased() {
            case "https": components.scheme = "wss"
            case "http": components.scheme = "ws"
            default: return nil
        }
        components.queryItems = [URLQueryItem(name: "device", value: device)]

        return components.url
    }

    public func resume() {
        let connected = state.withLockedValue { state -> (any KeepTalkingPassKVSocketStream)? in
            guard !state.finished else { return nil }
            state.failures = 0
            guard state.loop != nil else {
                state.loop = Task { await self.run() }
                return nil
            }
            if let stream = state.stream { return stream }
            if let wait = state.wait {
                wait.cancel()
            } else {
                state.nudged = true
            }

            return nil
        }
        guard let connected else { return }
        Task {
            do {
                try await connected.ping()
            } catch {
                connected.close()
            }
        }
    }

    public func stop() {
        let (loop, wait, stream) = state.withLockedValue { state in
            defer {
                state.finished = true
                state.loop = nil
                state.wait = nil
                state.stream = nil
            }

            return (state.loop, state.wait, state.stream)
        }
        loop?.cancel()
        wait?.cancel()
        stream?.close()
        continuation.finish()
    }

    public func send(_ payload: String, to device: String? = nil) async throws {
        guard let stream = state.withLockedValue({ $0.stream }) else {
            throw KeepTalkingPassKVSocketError.notConnected
        }
        let frame = try JSONEncoder().encode(Outgoing(to: device, payload: payload))
        try await stream.send(String(decoding: frame, as: UTF8.self))
    }

    static func next(after failure: any Error) -> Next {
        guard let failure = failure as? KeepTalkingPassKVSocketError else { return .retry }
        switch failure {
            case .refused(status: 401), .refused(status: 403), .closed(code: 4001): return .ended
            case .refused(status: 404), .closed(code: 4000): return .parked
            default: return .retry
        }
    }

    static func wait(after failures: Int) -> Duration {
        .seconds(min(30, 1 << min(max(failures, 1) - 1, 5)))
    }

    private func run() async {
        while !Task.isCancelled {
            let (failure, connectedAt) = await serve()
            let stream = state.withLockedValue { state -> (any KeepTalkingPassKVSocketStream)? in
                defer { state.stream = nil }
                return state.stream
            }
            stream?.close()
            guard !Task.isCancelled else { return }
            switch Self.next(after: failure) {
                case .ended:
                    continuation.yield(.ended)
                    stop()
                    return
                case .parked:
                    await pause(nil)
                case .retry:
                    let steady = connectedAt.map { $0.duration(to: now()) >= Self.steady } ?? false
                    let failures = state.withLockedValue { state -> Int in
                        if steady { state.failures = 0 }
                        state.failures += 1
                        return state.failures
                    }
                    await pause(Self.wait(after: failures) * jitter())
            }
        }
    }

    private func serve() async -> (failure: any Error, connectedAt: ContinuousClock.Instant?) {
        var connectedAt: ContinuousClock.Instant?
        do {
            let stream = try await open()
            let installed = state.withLockedValue { state -> Bool in
                guard !state.finished else { return false }
                state.stream = stream
                state.nudged = false
                return true
            }
            guard installed else {
                stream.close()
                return (CancellationError(), nil)
            }
            connectedAt = now()
            continuation.yield(.connected)
            while !Task.isCancelled {
                deliver(try await stream.receive())
            }

            return (CancellationError(), connectedAt)
        } catch {
            return (error, connectedAt)
        }
    }

    private func deliver(_ text: String) {
        guard let frame = try? JSONDecoder().decode(Incoming.self, from: Data(text.utf8)) else { return }
        if let changed = frame.changed { continuation.yield(.changed(changed)) }
        if let message = frame.message { continuation.yield(.message(message)) }
    }

    private func pause(_ duration: Duration?) async {
        let sleep = sleep
        let wait = state.withLockedValue { state -> Task<Void, Never>? in
            guard !state.nudged, !state.finished else {
                state.nudged = false
                return nil
            }
            let wait = Task {
                guard let duration else {
                    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
                    return
                }
                try? await sleep(duration)
            }
            state.wait = wait
            return wait
        }
        await wait?.value
        state.withLockedValue { $0.wait = nil }
    }
}
