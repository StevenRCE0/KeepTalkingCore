import Foundation

/// One whole set kept equal between peers: a digest to spot a difference, the
/// whole set paged across when there is one, a merge, and a push of whatever
/// the other side turns out to lack.
struct KeepTalkingSyncSet<Item, Cursor>: Sendable
where Item: Codable & Sendable, Cursor: Codable & Sendable & Hashable & Comparable {
    let items: @Sendable () async throws -> [Item]
    let cursor: @Sendable (Item) -> Cursor
    let digest: @Sendable ([Item]) -> Data
    let merge: @Sendable ([Item]) async throws -> Void
    let send: @Sendable ([Item]) -> Void

    func localDigest() async throws -> Data {
        digest(try await canonicalItems())
    }

    func page(before: Cursor?) async throws -> (items: [Item], nextBefore: Cursor?) {
        KeepTalkingContextSyncPage.newestFirst(
            try await canonicalItems(),
            before: before,
            key: cursor
        )
    }

    func firstPage(
        unlessMatching remoteDigest: Data?
    ) async throws -> (items: [Item], nextBefore: Cursor?)? {
        let local = try await canonicalItems()
        guard remoteDigest != digest(local) else { return nil }
        return KeepTalkingContextSyncPage.newestFirst(local, key: cursor)
    }

    func absorb<Request, Result>(
        firstPage: [Item],
        nextBefore: Cursor?,
        request: (Cursor) -> Request,
        dispatch: (Request) async throws -> Result
    ) async throws
    where
        Request: KeepTalkingSyncPageRequest, Result: KeepTalkingSyncSetPageResult,
        Request.Cursor == Cursor, Result.Cursor == Cursor, Result.Item == Item
    {
        let remote = try await collectSyncSetPages(
            firstPage: firstPage,
            nextBefore: nextBefore,
            request: request,
            dispatch: dispatch
        )
        try await merge(remote)

        let local = try await canonicalItems()
        guard digest(local) != digest(remote) else { return }
        let held = Set(remote.map(cursor))
        publish(local.filter { !held.contains(cursor($0)) })
    }

    func publish(_ items: [Item]) {
        var remaining = items.sorted { cursor($0) < cursor($1) }
        while !remaining.isEmpty {
            let page = KeepTalkingContextSyncPage.page(remaining).items
            guard !page.isEmpty else { return }
            remaining.removeFirst(page.count)
            send(page)
        }
    }

    private func canonicalItems() async throws -> [Item] {
        try await items().sorted { cursor($0) < cursor($1) }
    }
}
