import Foundation

/// The one bidirectional stream a wake service connection carries, however
/// the transport reaches the service.
protocol KeepTalkingWakeStream: Sendable {
    func write(_ data: Data) async throws
    func readExact(_ count: Int) async throws -> Data
    func close()
}

/// Requests to the wake service go out one at a time, so each response
/// pairs with its request. The stream opens on first use, and a stream that
/// died since the last request is reopened once.
actor KeepTalkingWakeChannel {
    private var stream: (any KeepTalkingWakeStream)?
    private var tail: Task<Void, Never>?

    func exchange(
        _ request: KeepTalkingWakeFrame.Request,
        open: @escaping @Sendable () async throws -> any KeepTalkingWakeStream
    ) async throws -> KeepTalkingWakeFrame.Response {
        let frame = try KeepTalkingWakeFrame.encode(request)
        let previous = tail
        let turn = Task { () async throws -> KeepTalkingWakeFrame.Response in
            await previous?.value
            return try await self.perform(frame, open: open)
        }
        tail = Task { _ = try? await turn.value }
        return try await turn.value
    }

    private func perform(
        _ frame: Data,
        open: @Sendable () async throws -> any KeepTalkingWakeStream
    ) async throws -> KeepTalkingWakeFrame.Response {
        let reused = stream != nil
        do {
            return try await roundTrip(frame, open: open)
        } catch {
            stream?.close()
            stream = nil
            guard reused else { throw error }
            return try await roundTrip(frame, open: open)
        }
    }

    private func roundTrip(
        _ frame: Data,
        open: @Sendable () async throws -> any KeepTalkingWakeStream
    ) async throws -> KeepTalkingWakeFrame.Response {
        let current: any KeepTalkingWakeStream
        if let stream {
            current = stream
        } else {
            current = try await open()
            stream = current
        }
        try await current.write(frame)
        let length = try KeepTalkingWakeFrame.frameLength(fromPrefix: try await current.readExact(4))
        return try KeepTalkingWakeFrame.decodeResponse(try await current.readExact(length))
    }
}
