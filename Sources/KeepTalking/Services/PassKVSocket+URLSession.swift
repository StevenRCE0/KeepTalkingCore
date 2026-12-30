#if canImport(Darwin)
import Foundation
import NIOConcurrencyHelpers

extension KeepTalkingPassKVSocket {
    public convenience init(url: URL, cookie: String) {
        self.init(open: { try await WebSocket.open(url: url, cookie: cookie) })
    }

    struct WebSocket: KeepTalkingPassKVSocketStream {
        static let keepAlive: Duration = .seconds(25)
        static let pongLimit: Duration = .seconds(10)

        let session: URLSession
        let task: URLSessionWebSocketTask
        let beat: Task<Void, Never>

        static func open(url: URL, cookie: String) async throws -> WebSocket {
            var request = URLRequest(url: url)
            request.httpShouldHandleCookies = false
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            let handshake = Handshake()
            let session = URLSession(configuration: .ephemeral, delegate: handshake, delegateQueue: nil)
            let task = session.webSocketTask(with: request)
            do {
                try await handshake.finish(task)
            } catch {
                session.invalidateAndCancel()
                throw error
            }
            let beat = Task {
                while true {
                    try? await Task.sleep(for: keepAlive)
                    guard !Task.isCancelled else { return }
                    do {
                        try await ping(task)
                    } catch {
                        task.cancel(with: .goingAway, reason: nil)
                        return
                    }
                }
            }

            return WebSocket(session: session, task: task, beat: beat)
        }

        func receive() async throws -> String {
            while true {
                do {
                    if case .string(let text) = try await task.receive() { return text }
                } catch {
                    let code = task.closeCode.rawValue
                    guard code == URLSessionWebSocketTask.CloseCode.invalid.rawValue else {
                        throw KeepTalkingPassKVSocketError.closed(code: code)
                    }
                    throw error
                }
            }
        }

        func send(_ text: String) async throws {
            try await task.send(.string(text))
        }

        func ping() async throws {
            try await Self.ping(task)
        }

        func close() {
            beat.cancel()
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        // URLSession may call a pong handler twice, or never.
        private static func ping(_ task: URLSessionWebSocketTask) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let waiting = NIOLockedValueBox<CheckedContinuation<Void, any Error>?>(continuation)
                let settle: @Sendable (Result<Void, any Error>) -> Void = { result in
                    waiting.withLockedValue { slot -> CheckedContinuation<Void, any Error>? in
                        defer { slot = nil }
                        return slot
                    }?.resume(with: result)
                }
                task.sendPing { error in
                    if let error {
                        settle(.failure(error))
                    } else {
                        settle(.success(()))
                    }
                }
                Task {
                    try? await Task.sleep(for: pongLimit)
                    settle(.failure(URLError(.timedOut)))
                }
            }
        }
    }

    private final class Handshake: NSObject, URLSessionWebSocketDelegate, Sendable {
        private let opening = NIOLockedValueBox<CheckedContinuation<Void, any Error>?>(nil)

        func finish(_ task: URLSessionWebSocketTask) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    opening.withLockedValue { $0 = continuation }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol _: String?
        ) {
            settle(.success(()))
        }

        // Following a redirect would hand the session cookie to another host.
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let status = (task.response as? HTTPURLResponse)?.statusCode, status != 101 {
                settle(.failure(KeepTalkingPassKVSocketError.refused(status: status)))
            } else {
                settle(.failure(error ?? URLError(.networkConnectionLost)))
            }
        }

        private func settle(_ result: Result<Void, any Error>) {
            opening.withLockedValue { slot -> CheckedContinuation<Void, any Error>? in
                defer { slot = nil }
                return slot
            }?.resume(with: result)
        }
    }
}
#endif
