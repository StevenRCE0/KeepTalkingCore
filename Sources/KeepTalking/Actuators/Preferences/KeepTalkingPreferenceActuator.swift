import FluentKit
import Foundation

public enum KeepTalkingPreferenceActuator {
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func changePreferences(
        _ database: any Database,
        _ change: KeepTalkingPreferenceChange,
        by nodeID: UUID
    ) async throws -> KeepTalkingDirectTransactionDTO {
        try await KeepTalkingDirectTransactionActuator.commitDirectTransaction(
            .preference(change),
            by: nodeID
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
        let preferences = try await KeepTalkingPreferences.find(localNodeID, on: database)

        return KeepTalkingNotificationSettings(
            localNodeID: localNodeID,
            ownedNodeIDs: Set(owned),
            preferences: preferences?.notifications ?? .init()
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
        let adopted = try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions(
            rows.filter(\.body.isPreference))(database)
        for transaction in adopted {
            _ =
                try await KeepTalkingDirectTransactionActuator
                .applyDirectTransaction(transaction, to: localNodeID)(database)
        }

        return true
    }
}
