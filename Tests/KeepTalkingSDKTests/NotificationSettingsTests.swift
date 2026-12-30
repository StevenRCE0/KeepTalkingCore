import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct NotificationSettingsTests {
    private let mac = UUID()
    private let phone = UUID()
    private let friend = UUID()
    private let context = UUID()

    private func settings(
        _ changes: KeepTalkingPreferenceChange...
    ) -> KeepTalkingNotificationSettings {
        var preferences = KeepTalkingNotificationPreferences()
        for change in changes { preferences.apply(change) }
        return KeepTalkingNotificationSettings(
            localNodeID: phone, ownedNodeIDs: [mac], preferences: preferences)
    }

    private func agent(on node: UUID?) -> KeepTalkingNotificationEvent {
        .message(from: .autonomous(name: "ai", node: node))
    }

    private func person(_ node: UUID) -> KeepTalkingNotificationEvent {
        .message(from: .node(node: node))
    }

    @Test("everything alerts by default, except what the user typed on another device")
    func defaults() {
        let settings = settings()
        #expect(settings.delivery(of: person(friend), in: context) == .alert)
        #expect(settings.delivery(of: agent(on: friend), in: context) == .alert)
        #expect(settings.delivery(of: agent(on: mac), in: context) == .alert)
        #expect(settings.delivery(of: .approval(host: mac), in: context) == .alert)
        #expect(settings.delivery(of: person(mac), in: context) == .ignored)
    }

    @Test("a conversation's level sits on top of the account's, and clearing it brings the account's back")
    func layering() {
        var settings = settings(
            .init(.notificationLevel(.muted)), .init(.notificationLevel(.peopleOnly), for: .context(context)))
        #expect(settings.delivery(of: person(friend), in: context) == .alert)
        #expect(settings.delivery(of: agent(on: friend), in: context) == .quiet)
        #expect(settings.delivery(of: person(friend), in: UUID()) == .quiet)

        settings.preferences.apply(KeepTalkingPreferenceChange(.notificationLevel(nil), for: .context(context)))
        #expect(settings.delivery(of: person(friend), in: context) == .quiet)
    }

    @Test("own agents can be ignored without touching anyone else's")
    func ownAgents() {
        let settings = settings(.init(.ownAgentReplyNotifications(false)))
        #expect(settings.delivery(of: agent(on: mac), in: context) == .ignored)
        #expect(settings.delivery(of: agent(on: phone), in: context) == .ignored)
        #expect(settings.delivery(of: agent(on: nil), in: context) == .ignored)
        #expect(settings.delivery(of: agent(on: friend), in: context) == .alert)
    }

    @Test("a muted person is quiet everywhere, and so is their agent")
    func mutedPerson() {
        let settings = settings(
            .init(.notificationsMuted(true), for: .node(friend)),
            .init(.notificationLevel(.everything), for: .context(context)))
        #expect(settings.delivery(of: person(friend), in: context) == .quiet)
        #expect(settings.delivery(of: agent(on: friend), in: context) == .quiet)
        #expect(settings.delivery(of: person(UUID()), in: context) == .alert)
    }

    @Test("remote approvals are an option; a request to this device always alerts")
    func approvals() {
        let settings = settings(
            .init(.remoteApprovalNotifications(false)), .init(.notificationLevel(.muted)),
            .init(.notificationsMuted(true), for: .node(friend)))
        #expect(settings.delivery(of: .approval(host: mac), in: context) == .ignored)
        #expect(settings.delivery(of: .approval(host: phone), in: context) == .alert)
    }

    @Test("a transaction changes the stored preferences once applied, and an outdated one changes nothing")
    func stored() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        for id in [phone, mac] { try await KeepTalkingNode(id: id).save(on: store.database) }
        try await KeepTalkingNodeRelation(fromID: phone, toID: mac, relationship: .owner).save(on: store.database)
        try await KeepTalkingPreferenceActuator.changePreferences(
            KeepTalkingPreferenceChange(.notificationLevel(.peopleOnly)), by: phone)(store.database)

        func remote(_ level: KeepTalkingNotificationLevel, version: Int) -> KeepTalkingDirectTransactionDTO {
            KeepTalkingDirectTransactionDTO(
                body: .preference(KeepTalkingPreferenceChange(.notificationLevel(level), for: .context(context))),
                versionCounter: version,
                versionWriter: mac
            )
        }
        func current() async throws -> KeepTalkingNotificationSettings {
            try await KeepTalkingPreferenceActuator.notificationSettings(localNodeID: phone)(store.database)
        }
        let newer = remote(.muted, version: 6)
        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions([newer])(store.database)
        #expect(try await current().contextLevels.isEmpty)

        #expect(try await KeepTalkingDirectTransactionActuator.applyDirectTransaction(newer, to: phone)(store.database))
        let older = remote(.everything, version: 5)
        #expect(
            try await !KeepTalkingDirectTransactionActuator.applyDirectTransaction(older, to: phone)(store.database))

        let settings = try await current()
        #expect(settings.level == .peopleOnly)
        #expect(settings.level(in: context) == .muted)
        #expect(settings.ownedNodeIDs == [mac])
        #expect(try await KeepTalkingPreferences.query(on: store.database).count() == 1)
        let unapplied = try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)
    }

    @Test("a row stored before a field existed still reads, with that field's default")
    func missingFields() throws {
        let row = Data(#"{"level":"peopleOnly","addedLater":1}"#.utf8)
        let settings = KeepTalkingNotificationSettings(
            localNodeID: phone,
            preferences: try JSONDecoder().decode(KeepTalkingNotificationPreferences.self, from: row))
        #expect(settings.level == .peopleOnly)
        #expect(settings.alertsForOwnAgentReplies)
        #expect(settings.alertsForRemoteApprovals)
        #expect(settings.contextLevels.isEmpty)
        #expect(settings.mutedNodeIDs.isEmpty)
    }

    @Test("a row of a kind this build doesn't know is skipped, not the whole batch")
    func lenientBatch() throws {
        let known = KeepTalkingDirectTransactionDTO(
            body: .contextName(contextID: context, name: "Plans"), versionCounter: 1, versionWriter: mac)
        let encoded = try JSONEncoder().encode(KeepTalkingDirectTransactionSyncEnvelope.push([known, known]))
        let text = String(decoding: encoded, as: UTF8.self)
        let range = try #require(text.range(of: "contextName"))
        let newer = text.replacingCharacters(in: range, with: "fromTheFuture")

        let decoded = try JSONDecoder().decode(
            KeepTalkingDirectTransactionSyncEnvelope.self, from: Data(newer.utf8))
        guard case .push(let rows) = decoded else {
            Issue.record("expected a push")
            return
        }
        #expect(rows.elements == [known])
    }

    @Test("pages keep the shape older builds read")
    func pageShape() throws {
        let page = KeepTalkingDirectTransactionPageResult(request: UUID(), page: [], nextBefore: nil)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any]
        #expect(object?["items"] is [Any])
    }
}
