#if canImport(IrohLib)
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

/// Two devices in one process, each with a radio on a memory medium, and no
/// relay at all: everything the hosts learn and send goes over the radios'
/// shared links.
@Suite(.serialized)
struct BluetoothRadioSharingTests {
    typealias Host = KeepTalkingIrohTransportHost
    typealias Radio = KeepTalkingBluetoothRadio

    final class Inbox: Sendable {
        let nodes = NIOLockedValueBox<[UUID]>([])

        func has(_ id: UUID) -> Bool { nodes.withLockedValue { $0.contains(id) } }
    }

    struct Room {
        let attachment: any KeepTalkingTransportAttachment
        let inbox: Inbox

        func online(_ node: UUID) -> Bool { attachment.presence().online.contains(node) }
    }

    struct TimedOut: Error { let what: String }

    func eventually(_ what: String, seconds: Double = 40, _ check: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if check() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw TimedOut(what: what)
    }

    func host(on radio: Radio) -> Host {
        Host(
            configuration: .init(relayURL: "http://127.0.0.1:9/", bluetooth: .always),
            policy: .standard,
            radio: radio
        )
    }

    func room(on host: Host, context: UUID, node: UUID, secret: Data) async throws -> Room {
        let inbox = Inbox()
        let attachment = try await host.attach([.init(contextID: context, nodeID: node, secret: secret)]) { _, event in
            if case .envelope(let envelope, _) = event, let node = envelope as? KeepTalkingNode, let id = node.id {
                inbox.nodes.withLockedValue { $0.append(id) }
            }
        }[0]
        return Room(attachment: attachment, inbox: inbox)
    }

    func exchange(_ what: String, _ one: Room, _ other: Room) async throws {
        let (there, back) = (UUID(), UUID())
        try await eventually("\(what): one way") {
            try? one.attachment.send(KeepTalkingNode(id: there))
            return other.inbox.has(there)
        }
        try await eventually("\(what): and back") {
            try? other.attachment.send(KeepTalkingNode(id: back))
            return one.inbox.has(back)
        }
    }

    func secret() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }

    @Test(
        "hosts of one device share its radio: one session per nearby device carries all of them",
        .timeLimit(.minutes(4)))
    func hostsShareTheRadio() async throws {
        let air = MemoryAir()
        let (here, there) = (Radio(medium: air.medium()), Radio(medium: air.medium()))
        let (first, second, bystander) = (host(on: here), host(on: here), host(on: here))
        let remote = host(on: there)

        let (work, home, elsewhere) = (UUID(), UUID(), UUID())
        let (workSecret, homeSecret) = (secret(), secret())
        let (firstNode, secondNode, remoteNode) = (UUID(), UUID(), UUID())

        let firstWork = try await room(on: first, context: work, node: firstNode, secret: workSecret)
        let secondHome = try await room(on: second, context: home, node: secondNode, secret: homeSecret)
        _ = try await room(on: bystander, context: elsewhere, node: UUID(), secret: secret())
        let remoteWork = try await room(on: remote, context: work, node: remoteNode, secret: workSecret)
        let remoteHome = try await room(on: remote, context: home, node: remoteNode, secret: homeSecret)

        try await eventually("each host meets the remote device in its own context") {
            firstWork.online(remoteNode) && secondHome.online(remoteNode)
                && remoteWork.online(firstNode) && remoteHome.online(secondNode)
        }
        #expect(!firstWork.online(secondNode) && !secondHome.online(firstNode))
        #expect(here.openLinks().count == 1)
        #expect(there.openLinks().count == 1)

        try await exchange("first host", firstWork, remoteWork)
        try await exchange("second host", secondHome, remoteHome)
        #expect(!firstWork.inbox.nodes.withLockedValue { $0 }.isEmpty)
        #expect(
            Set(firstWork.inbox.nodes.withLockedValue { $0 }).isDisjoint(
                with: secondHome.inbox.nodes.withLockedValue { $0 }))
        #expect(here.openLinks().count == 1)

        await first.shutdown()
        try await eventually("the remote device sees the first host go") { !remoteWork.online(firstNode) }
        #expect(here.openLinks().count == 1)
        try await exchange("second host after the first left", secondHome, remoteHome)

        await second.shutdown()
        await bystander.shutdown()
        try await eventually("the session closes with its last host") {
            here.openLinks().isEmpty && there.openLinks().isEmpty
        }
        await remote.shutdown()
    }

    @Test("a host that claims the radio later joins the session that is already up", .timeLimit(.minutes(4)))
    func lateHostJoins() async throws {
        let air = MemoryAir()
        let (here, there) = (Radio(medium: air.medium()), Radio(medium: air.medium()))
        let (first, late, remote) = (host(on: here), host(on: here), host(on: there))

        let (work, home) = (UUID(), UUID())
        let (workSecret, homeSecret) = (secret(), secret())
        let (firstNode, lateNode, remoteNode) = (UUID(), UUID(), UUID())

        let firstWork = try await room(on: first, context: work, node: firstNode, secret: workSecret)
        let remoteWork = try await room(on: remote, context: work, node: remoteNode, secret: workSecret)
        let remoteHome = try await room(on: remote, context: home, node: remoteNode, secret: homeSecret)
        try await eventually("the first host meets the remote device") {
            firstWork.online(remoteNode) && remoteWork.online(firstNode)
        }
        let link = try #require(here.openLinks().first)

        let lateHome = try await room(on: late, context: home, node: lateNode, secret: homeSecret)
        try await eventually("the late host meets the remote device") {
            lateHome.online(remoteNode) && remoteHome.online(lateNode)
        }
        #expect(here.openLinks().count == 1)
        #expect(here.openLinks().first === link)
        try await exchange("late host", lateHome, remoteHome)
        try await exchange("first host", firstWork, remoteWork)

        for host in [first, late, remote] { await host.shutdown() }
    }

    @Test("the radio stops when its last holder lets go, and starts again for the next")
    func radioStopsWithoutHolders() async throws {
        let air = MemoryAir()
        let (medium, onlooker) = (air.medium(), air.medium())
        let radio = Radio(medium: medium)
        let (one, two) = (host(on: radio), host(on: radio))
        try await radio.claim(for: one)
        try await radio.claim(for: two)
        #expect(onlooker.nearby().count == 1)
        radio.release(from: one)
        try await Task.sleep(for: .milliseconds(100))
        #expect(onlooker.nearby().count == 1)
        radio.release(from: two)
        try await eventually("advertising stops", seconds: 5) { onlooker.nearby().isEmpty }
        try await radio.claim(for: one)
        #expect(onlooker.nearby().count == 1)
        radio.release(from: one)
    }
}
#endif
