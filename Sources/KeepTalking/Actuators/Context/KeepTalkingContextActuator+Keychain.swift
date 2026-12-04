import FluentKit
import Foundation

extension KeepTalkingContextActuator {
    /// Deletes every keychain item belonging to the identity behind `database`.
    @KeepTalkingOperation(.public)
    private static func deleteKeychainMaterial(
        _ database: any Database,
        keychain: any KeepTalkingKeychainStore
    ) async throws {
        let relationIDs = try await KeepTalkingNodeRelation.query(on: database)
            .all()
            .compactMap(\.id)
        let contextIDs = try await KeepTalkingContext.query(on: database)
            .all()
            .compactMap(\.id)
        let actionIDs = try await KeepTalkingAction.query(on: database)
            .all()
            .compactMap(\.id)

        var keys: [KeepTalkingKeychainKey] = []
        keys.append(contentsOf: relationIDs.map { .nodeIdentityPriv(relationID: $0) })
        keys.append(contentsOf: contextIDs.map { .groupSecret(contextID: $0) })
        keys.append(contentsOf: actionIDs.map { .mcpCredentials(actionID: $0) })

        for key in keys {
            try? await keychain.delete(key)
        }
    }
}
