import FluentKit
import Foundation

public enum KeepTalkingPreferenceActuator {
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func setPreference(
        _ database: any Database,
        _ preference: KeepTalkingPreference,
        by writer: UUID
    ) async throws -> KeepTalkingDirectTransactionDTO {
        try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .preference(preference),
            by: writer
        )(database)
    }

    @KeepTalkingOperation(.public)
    private static func notificationSettings(
        _ database: any Database,
        localNodeID: UUID
    ) async throws -> KeepTalkingNotificationSettings {
        let owned = try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id == localNodeID)
            .filter(\.$relationship == .owner)
            .all()
            .map(\.$to.id)
        let preferences = try await KeepTalkingDirectTransaction.query(on: database)
            .filter(\.$subject ~~ "preference/notifications.")
            .all()
            .compactMap { row -> KeepTalkingPreference? in
                guard case .preference(let preference) = row.body else { return nil }
                return preference
            }

        return KeepTalkingNotificationSettings(
            localNodeID: localNodeID,
            ownedNodeIDs: Set(owned),
            preferences: preferences
        )
    }

    /// Takes in settings another of the user's devices pushed while no link
    /// was up. False when the push carries something else.
    @KeepTalkingOperation(.public)
    private static func receivePushedPreferences(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> Bool {
        guard
            let rows = try? await KeepTalkingTransferActuator.decryptPushedPreferences(
                envelope,
                localNodeID: localNodeID,
                keychain: keychain
            )(database)
        else { return false }
        let isOwner =
            try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id == localNodeID)
            .filter(\.$to.$id == envelope.senderNodeID)
            .filter(\.$relationship == .owner)
            .first() != nil
        guard isOwner else { throw KeepTalkingClientError.notAuthorized }
        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions(rows.filter(\.body.isPreference))(
            database)

        return true
    }
}
