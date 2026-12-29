import Foundation
import NIOConcurrencyHelpers

@testable import KeepTalkingSDK

/// One end of a pipe held in memory. `spoil` lets a test damage what this
/// end writes, and `hold` keeps its writes waiting until the gate opens.
final class MemoryPipe: KeepTalkingBluetoothPipe, @unchecked Sendable {
    private struct State {
        var inbox: [Data] = []
        var reader: CheckedContinuation<Data?, Error>?
        var isEnded = false
    }

    private let state = NIOLockedValueBox(State())
    private let other = NIOLockedValueBox<MemoryPipe?>(nil)
    let spoil = NIOLockedValueBox<(@Sendable (Data) -> Data)?>(nil)
    let hold = NIOLockedValueBox<TestGate?>(nil)

    static func pair() -> (MemoryPipe, MemoryPipe) {
        let (one, two) = (MemoryPipe(), MemoryPipe())
        one.other.withLockedValue { $0 = two }
        two.other.withLockedValue { $0 = one }
        return (one, two)
    }

    func read() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLockedValue { state -> Data?? in
                if !state.inbox.isEmpty { return .some(state.inbox.removeFirst()) }
                if state.isEnded { return .some(nil) }
                state.reader = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func write(_ bytes: Data) async throws {
        await hold.withLockedValue { $0 }?.wait()
        guard !state.withLockedValue(\.isEnded), let other = other.withLockedValue({ $0 }) else {
            throw KeepTalkingBluetoothError.closed
        }
        other.take(spoil.withLockedValue { $0 }?(bytes) ?? bytes)
    }

    private func take(_ bytes: Data) {
        let reader = state.withLockedValue { state -> CheckedContinuation<Data?, Error>? in
            guard !state.isEnded else { return nil }
            guard let reader = state.reader else {
                state.inbox.append(bytes)
                return nil
            }
            state.reader = nil
            return reader
        }
        reader?.resume(returning: bytes)
    }

    func close() {
        end()
        other.withLockedValue { $0 }?.end()
    }

    private func end() {
        let reader = state.withLockedValue { state -> CheckedContinuation<Data?, Error>? in
            state.isEnded = true
            defer { state.reader = nil }
            return state.reader
        }
        reader?.resume(returning: nil)
    }
}

/// The air between devices in one process: each medium made here is one
/// device, sees the others while they advertise, and opens memory pipes to
/// them.
final class MemoryAir: Sendable {
    typealias Incoming = @Sendable (any KeepTalkingBluetoothPipe) -> Void

    private let advertising = NIOLockedValueBox<[String: (prefix: Data, incoming: Incoming)]>([:])

    func medium() -> Medium { Medium(air: self) }

    final class Medium: KeepTalkingBluetoothMedium {
        let deviceID = UUID().uuidString
        private let air: MemoryAir

        init(air: MemoryAir) {
            self.air = air
        }

        var isPoweredOn: Bool { true }

        func start(advertising prefix: Data, incoming: @escaping Incoming) async throws {
            air.advertising.withLockedValue { $0[deviceID] = (prefix, incoming) }
        }

        func stop() async {
            air.advertising.withLockedValue { $0[deviceID] = nil }
        }

        func nearby() -> [(deviceID: String, prefix: Data)] {
            air.advertising.withLockedValue { devices in
                devices.filter { $0.key != deviceID }.map { ($0.key, $0.value.prefix) }
            }
        }

        func open(deviceID: String) async throws -> any KeepTalkingBluetoothPipe {
            guard let incoming = air.advertising.withLockedValue({ $0[deviceID]?.incoming }) else {
                throw KeepTalkingBluetoothError.deviceGone
            }
            let (mine, theirs) = MemoryPipe.pair()
            incoming(theirs)
            return mine
        }
    }
}
