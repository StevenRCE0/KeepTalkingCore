import FluentKit
import Foundation

extension KeepTalkingWorkspaceActuator {
    @KeepTalkingOperation
    private static func threadWorkspace(
        _ kt: KeepTalkingClientContext,
        for threadID: UUID
    ) async throws -> URL {
        let dir = try await kt.threadWorkspaces.workspace(for: threadID)
        let existing = try? await KeepTalkingThreadWorkspace.query(on: kt.localStore.database)
            .filter(\.$thread.$id == threadID)
            .first()
        if existing == nil {
            let row = KeepTalkingThreadWorkspace(threadID: threadID, path: dir.path)
            try? await row.save(on: kt.localStore.database)
        }

        return dir
    }

    @KeepTalkingOperation
    private static func beginThreadWorkspaceRun(
        _ kt: KeepTalkingClientContext,
        _ threadID: UUID
    ) async {
        await kt.threadWorkspaces.beginRun(threadID: threadID)
    }

    @KeepTalkingOperation
    private static func endThreadWorkspaceRun(
        _ kt: KeepTalkingClientContext,
        _ threadID: UUID
    ) async {
        await kt.threadWorkspaces.endRun(threadID: threadID)
    }

    @KeepTalkingOperation
    private static func sealThreadWorkspace(
        _ kt: KeepTalkingClientContext,
        _ threadID: UUID
    ) async {
        await kt.threadWorkspaces.seal(threadID: threadID)
        if let row = try? await KeepTalkingThreadWorkspace.query(on: kt.localStore.database)
            .filter(\.$thread.$id == threadID)
            .first()
        {
            try? await row.delete(on: kt.localStore.database)
        }
    }

    @KeepTalkingOperation
    private static func reapOrphanThreadWorkspaces(_ kt: KeepTalkingClientContext) async {
        let rows =
            (try? await KeepTalkingThreadWorkspace.query(on: kt.localStore.database)
                .with(\.$thread)
                .all()) ?? []
        var liveThreadIDs = Set<UUID>()
        for row in rows {
            if let thread = row.$thread.value, thread.state != .archived {
                liveThreadIDs.insert(row.$thread.id)
            } else {
                await kt.threadWorkspaces.seal(threadID: row.$thread.id)
                try? await row.delete(on: kt.localStore.database)
            }
        }
        await kt.threadWorkspaces.reapOrphans(
            liveThreadIDs: liveThreadIDs,
            maxAge: 7 * 24 * 60 * 60
        )
    }
}
