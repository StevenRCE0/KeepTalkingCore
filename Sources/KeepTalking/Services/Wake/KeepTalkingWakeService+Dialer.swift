#if canImport(IrohLib)
import Foundation
import IrohLib
import NIOConcurrencyHelpers

extension KeepTalkingWakeService {
    /// Dials the SFU behind `relayURL` from an endpoint of its own, bound on
    /// first use, apart from the process's transport.
    public convenience init(relayURL: String, sfuEndpointID: String? = nil) {
        let dialer = Dialer(relayURL: relayURL, sfuEndpointID: sfuEndpointID)
        self.init(
            relayURL: relayURL,
            sfuEndpointID: sfuEndpointID,
            open: { try await dialer.open() },
            close: { await dialer.close() }
        )
    }

    private final class Dialer: Sendable {
        let relayURL: String
        let sfuEndpointID: String?
        private let state = NIOLockedValueBox(State())

        private struct State {
            var endpoint: Task<Endpoint, Error>?
            var sfuID: String?
        }

        init(relayURL: String, sfuEndpointID: String?) {
            self.relayURL = relayURL
            self.sfuEndpointID = sfuEndpointID
        }

        func open() async throws -> any KeepTalkingWakeStream {
            let endpoint = try await endpoint()
            let connection = try await endpoint.connect(
                addr: EndpointAddr(
                    id: try EndpointId.fromString(s: try await sfuID()),
                    relayUrl: relayURL,
                    addresses: []
                ),
                alpn: KeepTalkingWakeFrame.alpn
            )
            let stream = try await connection.openBi()
            return Stream(connection: connection, send: stream.send(), recv: stream.recv())
        }

        func close() async {
            let task = state.withLockedValue { state -> Task<Endpoint, Error>? in
                defer { state.endpoint = nil }
                return state.endpoint
            }
            try? await task?.value.close()
        }

        /// A failed bind is retried on the next request.
        private func endpoint() async throws -> Endpoint {
            let relayURL = relayURL
            let task = state.withLockedValue { state in
                if let task = state.endpoint { return task }
                let task = Task {
                    try await Endpoint.bind(
                        options: EndpointOptions(
                            preset: presetMinimal(),
                            alpns: [],
                            relayMode: try RelayMode.customFromUrls(urls: [relayURL])
                        )
                    )
                }
                state.endpoint = task
                return task
            }
            do {
                return try await task.value
            } catch {
                state.withLockedValue { $0.endpoint = nil }
                throw error
            }
        }

        private func sfuID() async throws -> String {
            if let sfuEndpointID, !sfuEndpointID.isEmpty { return sfuEndpointID }
            if let cached = state.withLockedValue({ $0.sfuID }) { return cached }
            let info = try await KeepTalkingSFUInfo.fetch(relayURL: relayURL)
            state.withLockedValue { $0.sfuID = info.sfu }
            return info.sfu
        }
    }

    private struct Stream: KeepTalkingWakeStream {
        let connection: Connection
        let send: SendStream
        let recv: RecvStream

        func write(_ data: Data) async throws {
            try await send.writeAll(buf: data)
        }

        func readExact(_ count: Int) async throws -> Data {
            try await recv.readExact(size: UInt32(count))
        }

        func close() {
            try? connection.close(errorCode: 0, reason: Data("wake reset".utf8))
        }
    }
}
#endif
