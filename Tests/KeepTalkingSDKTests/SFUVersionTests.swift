#if canImport(IrohLib) && canImport(Network)
import Foundation
import NIOConcurrencyHelpers
import Network
import Testing

@testable import KeepTalkingSDK

struct SFUVersionTests {
    @Test(
        "A relay on a higher version means this build is out of date; a lower or missing one doesn't",
        arguments: [
            (#","version":\#(KeepTalkingIrohSFUFrame.version)"#, KeepTalkingSFUInfo.Compatibility.matches),
            (#","version":\#(KeepTalkingIrohSFUFrame.version + 1)"#, .clientOutdated),
            (#","version":\#(KeepTalkingIrohSFUFrame.version - 1)"#, .relayOutdated),
            (#","alpn":"keeptalking/sfu/2""#, .relayOutdated),
        ])
    func compatibility(_ field: String, _ expected: KeepTalkingSFUInfo.Compatibility) throws {
        let document = Data(#"{"sfu":"id","relay":"https://relay.test/"\#(field),"qad_port":7842}"#.utf8)
        let info = try JSONDecoder().decode(KeepTalkingSFUInfo.self, from: document)
        #expect(info.compatibility == expected)
        #expect(info.qadPort == 7842)
    }

    @Test("The host says when the relay outgrows it, and when it no longer does", .timeLimit(.minutes(1)))
    func hostReportsChanges() async throws {
        let relay = try await InfoRoute(version: KeepTalkingIrohSFUFrame.version + 1)
        defer { withExtendedLifetime(relay) {} }
        let host = KeepTalkingIrohTransportHost(configuration: .init(relayURL: relay.url))
        var outdated = host.outdated.makeAsyncIterator()
        try await host.start()
        #expect(await outdated.next() == true)

        relay.version.withLockedValue { $0 = KeepTalkingIrohSFUFrame.version }
        host.networkChanged()
        #expect(await outdated.next() == false)

        await host.shutdown()
        #expect(await outdated.next() == nil)
    }
}

/// Answers every request with the info document.
private final class InfoRoute: Sendable {
    let version: NIOLockedValueBox<Int>
    private let listener: NWListener

    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/" }

    init(version: Int) async throws {
        let version = NIOLockedValueBox(version)
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let body = #"{"sfu":"unreachable","version":\#(version.withLockedValue { $0 })}"#
                let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(
                    content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: .global())
        }
        self.version = version
        self.listener = listener
    }

    deinit { listener.cancel() }
}
#endif
