import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    struct TurningPointOpening {
        var markIDs: [UUID]
        var previous: String?
        var current: String?
    }

    struct TurningPointThreading {
        var messages: [KeepTalkingContextMessage]
        var position: [UUID: Int]
        var openings: [Int: TurningPointOpening]
        var threadDTOs: [KeepTalkingThreadDTO]

        var boundaries: [Int] { openings.keys.filter { $0 > 0 }.sorted() }
    }

    @KeepTalkingOperation
    private static func turningPointMarkThreading(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> [KeepTalkingThreadDTO] {
        try await turningPointThreading(in: contextID)(kt).threadDTOs
    }

    static let maximumTopicNameBytes = 256

    @KeepTalkingOperation
    private static func turningPointThreading(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> TurningPointThreading {
        let db = kt.localStore.database
        let messages = try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$context.$id == contextID)
            .all()
            .sortedForSync()
        var position: [UUID: Int] = [:]
        for (index, message) in messages.enumerated() {
            if let id = message.id { position[id] = index }
        }
        guard messages.first?.id != nil else {
            return TurningPointThreading(
                messages: messages,
                position: position,
                openings: [:],
                threadDTOs: []
            )
        }
        let keys = messages.map(messagePageKey)
        var tombstones: [UUID: KeepTalkingMessageTombstone] = [:]
        for tombstone in try await messageTombstones(in: contextID)(db) {
            tombstones[tombstone.messageID] = tombstone
        }

        var marksByTarget:
            [UUID: (
                key: KeepTalkingContextSyncPageKey, index: Int, markIDs: [UUID], previous: String?,
                current: String?
            )] = [:]
        for message in messages {
            guard
                let markID = message.id,
                case .markTurningPoint(let messageID, let previousTopicName, let currentTopicName) =
                    message.type
            else {
                continue
            }
            var mark:
                (
                    key: KeepTalkingContextSyncPageKey, index: Int, markIDs: [UUID],
                    previous: String?, current: String?
                )
            if let existing = marksByTarget[messageID] {
                mark = existing
            } else if let held = position[messageID] {
                mark = (keys[held], held, [], nil, nil)
            } else if let tombstone = tombstones[messageID],
                let next = keys.firstIndex(where: { $0 > tombstone.pageKey })
            {
                mark = (tombstone.pageKey, next, [], nil, nil)
            } else {
                continue
            }
            mark.markIDs.append(markID)
            if let previous = normalizedTopicName(previousTopicName) { mark.previous = previous }
            if let current = normalizedTopicName(currentTopicName) { mark.current = current }
            marksByTarget[messageID] = mark
        }

        var landing:
            [Int: [(
                key: KeepTalkingContextSyncPageKey, markIDs: [UUID], previous: String?,
                current: String?
            )]] = [:]
        for mark in marksByTarget.values {
            landing[mark.index, default: []].append(
                (mark.key, mark.markIDs, mark.previous, mark.current)
            )
        }
        var openings: [Int: TurningPointOpening] = [:]
        for (index, marks) in landing {
            let ordered = marks.sorted { $0.key < $1.key }
            openings[index] = TurningPointOpening(
                markIDs: ordered.flatMap { $0.markIDs },
                previous: ordered.lazy.compactMap { $0.previous }.first,
                current: ordered.reversed().lazy.compactMap { $0.current }.first
            )
        }

        let starts = [0] + openings.keys.filter { $0 > 0 }.sorted()

        var threadDTOs: [KeepTalkingThreadDTO] = []
        for (offset, start) in starts.enumerated() {
            guard let startMessageID = messages[start].id else { continue }
            let nextStart = offset + 1 < starts.count ? starts[offset + 1] : nil
            let topicName = nextStart.flatMap { openings[$0]?.previous } ?? openings[start]?.current

            threadDTOs.append(
                KeepTalkingThreadDTO(
                    startMessageID: startMessageID,
                    endMessageID: nextStart.flatMap { messages[$0 - 1].id },
                    topicName: topicName.map(cappedTopicName)
                )
            )
        }

        return TurningPointThreading(
            messages: messages,
            position: position,
            openings: openings,
            threadDTOs: threadDTOs
        )
    }

    static func cappedTopicName(_ name: String) -> String {
        guard name.utf8.count > maximumTopicNameBytes else { return name }
        var capped = ""
        var bytes = 0
        for character in name {
            let size = character.utf8.count
            guard bytes + size <= maximumTopicNameBytes else { break }
            capped.append(character)
            bytes += size
        }
        return capped
    }

    // MARK: - Applying the derivation

    @discardableResult
    @KeepTalkingOperation
    private static func applyLocalTurningPointMarkThreading(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> Bool {
        try await kt.threadingGate.run(for: contextID) { [client = kt.client] in
            try await withKeepTalkingClient(client.context) { kt in
                try await rethread(
                    kt,
                    try await turningPointMarkThreading(in: contextID)(kt),
                    in: contextID
                )
            }
        }
    }

    @discardableResult
    @KeepTalkingOperation
    private static func applyTurningPointMarkThreading(
        _ kt: KeepTalkingClientContext,
        _ threadDTOs: [KeepTalkingThreadDTO],
        in contextID: UUID
    ) async throws -> Bool {
        try await kt.threadingGate.run(for: contextID) { [client = kt.client] in
            try await withKeepTalkingClient(client.context) { kt in
                try await rethread(kt, threadDTOs, in: contextID)
            }
        }
    }

    static func rethread(
        _ kt: KeepTalkingClientContext,
        _ threadDTOs: [KeepTalkingThreadDTO],
        in contextID: UUID
    ) async throws -> Bool {
        guard !threadDTOs.isEmpty else { return false }
        let db = kt.localStore.database

        guard let context = try await KeepTalkingContext.find(contextID, on: db) else {
            throw KeepTalkingClientError.missingContext(contextID)
        }
        let messages = try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$context.$id == contextID)
            .all()
            .sortedForSync()
        var position: [UUID: Int] = [:]
        for (index, message) in messages.enumerated() {
            if let id = message.id { position[id] = index }
        }
        guard
            threadDTOs.allSatisfy({
                position[$0.startMessageID] != nil
                    && ($0.endMessageID.map { position[$0] != nil } ?? true)
            })
        else {
            return false
        }
        let bounds = threadDTOs.map { dto in
            position[
                dto.startMessageID]!...(dto.endMessageID.map { position[$0]! }
                ?? messages.count - 1)
        }

        let rows = try await threads(for: contextID)(kt)
        var unplaced = rows
        var placed = [KeepTalkingThread?](repeating: nil, count: threadDTOs.count)
        for (index, dto) in threadDTOs.enumerated() where dto.endMessageID != nil {
            if let found = unplaced.firstIndex(where: { $0.$startMessage.id == dto.startMessageID }) {
                placed[index] = unplaced.remove(at: found)
            }
        }
        if let liveIndex = threadDTOs.lastIndex(where: { $0.endMessageID == nil }) {
            let startID = threadDTOs[liveIndex].startMessageID
            func start(_ row: KeepTalkingThread) -> Int? {
                row.$startMessage.id.flatMap { position[$0] }
            }
            let live = unplaced.indices.filter { unplaced[$0].state == .contextMain }
            let found =
                live.filter { start(unplaced[$0]) != nil }
                .max { start(unplaced[$0])! < start(unplaced[$1])! }
                ?? unplaced.indices.first { unplaced[$0].$startMessage.id == startID }
                ?? live.first
            if let found {
                placed[liveIndex] = unplaced.remove(at: found)
            }
        }

        var flagsByThread = [[UUID]](repeating: [], count: threadDTOs.count)
        var flagged = Set<UUID>()
        for row in placed.compactMap({ $0 }) + unplaced {
            for id in row.chitterChatter where flagged.insert(id).inserted {
                guard
                    let index = position[id],
                    let owner = bounds.firstIndex(where: { $0.contains(index) })
                else {
                    continue
                }
                flagsByThread[owner].append(id)
            }
        }

        var changed = false
        var mappingsChanged = false
        for row in unplaced {
            if let id = row.id {
                await KeepTalkingWorkspaceActuator.sealThreadWorkspace(id)(kt)
            }
            try await row.delete(on: db)
            changed = true
        }

        for (index, dto) in threadDTOs.enumerated() {
            let thread: KeepTalkingThread
            var dirty = false
            if let row = placed[index] {
                thread = row
            } else {
                thread = KeepTalkingThread(
                    context: context,
                    startMessage: nil,
                    endMessage: nil,
                    state: .stored
                )
                dirty = true
            }
            let state: KeepTalkingThreadState =
                dto.endMessageID == nil
                ? .contextMain
                : (thread.state == .archived ? .archived : .stored)
            if thread.$startMessage.id != dto.startMessageID {
                thread.$startMessage.id = dto.startMessageID
                dirty = true
            }
            if thread.$endMessage.id != dto.endMessageID {
                thread.$endMessage.id = dto.endMessageID
                dirty = true
            }
            if thread.state != state {
                thread.state = state
                dirty = true
            }
            if Set(thread.chitterChatter) != Set(flagsByThread[index]) {
                let kept = thread.chitterChatter.filter(flagsByThread[index].contains)
                thread.chitterChatter = kept + flagsByThread[index].filter { !kept.contains($0) }
                dirty = true
            }

            let formerName = normalizedTopicName(thread.summary)
            let topicName = normalizedTopicName(dto.topicName)
            if let topicName, topicName != formerName {
                thread.summary = topicName
                dirty = true
            }
            if dirty {
                try await thread.save(on: db)
                changed = true
            }
            if let topicName, topicName != formerName, let threadID = thread.id {
                let alias = try await KeepTalkingNodesActuator.alias(for: .thread(threadID))(db)
                if alias == nil || normalizedTopicName(alias) == formerName {
                    try await KeepTalkingNodesActuator.setAlias(
                        topicName,
                        for: .thread(threadID)
                    )(db)
                    mappingsChanged = true
                }
            }
        }

        if mappingsChanged {
            kt.signals.mappingChanges.send(())
        }
        if changed || mappingsChanged {
            kt.signals.threadChanges.send(contextID)
        }
        if changed {
            kt.signals.semanticIndexReconciliations.send(contextID)
        }
        return true
    }

    static func normalizedTopicName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension KeepTalkingMessagingActuator {
    /// Every thread of `contextID` with its start and end keys.
    @KeepTalkingOperation(.public)
    private static func threadBoundaries(
        _ database: any Database,
        in contextID: UUID
    ) async throws -> [KeepTalkingThreadBoundary] {
        let threads = try await KeepTalkingThread.query(on: database)
            .filter(\.$context.$id == contextID)
            .sort(\.$createdAt)
            .all()
        let ids = threads.flatMap { [$0.$startMessage.id, $0.$endMessage.id].compactMap { $0 } }
        let keys = try await messageKeys(for: ids, in: contextID)(database)
        return threads.compactMap { thread in
            guard let threadID = thread.id else { return nil }
            return KeepTalkingThreadBoundary(
                threadID: threadID,
                state: thread.state,
                createdAt: thread.createdAt,
                start: thread.$startMessage.id.flatMap { keys[$0] },
                end: thread.$endMessage.id.flatMap { keys[$0] }
            )
        }
    }

    /// The thread `threadID` rows, or nil when it does not resolve.
    @KeepTalkingOperation(.public)
    private static func threadRange(
        _ database: any Database,
        _ threadID: UUID
    ) async throws -> KeepTalkingMessageRange? {
        guard let thread = try await KeepTalkingThread.find(threadID, on: database) else {
            return nil
        }
        let contextID = thread.$context.id
        let ids = [thread.$startMessage.id, thread.$endMessage.id].compactMap { $0 }
        let keys = try await messageKeys(for: ids, in: contextID)(database)
        return KeepTalkingThreadBoundary(
            threadID: threadID,
            state: thread.state,
            createdAt: thread.createdAt,
            start: thread.$startMessage.id.flatMap { keys[$0] },
            end: thread.$endMessage.id.flatMap { keys[$0] }
        ).range
    }

    /// Every resolving thread laid over the context's rows.
    @KeepTalkingOperation(.public)
    private static func threadLayout(
        _ database: any Database,
        in contextID: UUID
    ) async throws -> KeepTalkingThreadLayout {
        let sql = try MessageRangeReader.sql(database)
        let total = try await MessageRangeReader.count(in: contextID, range: .all, on: sql)
        var spans: [KeepTalkingThreadSpan] = []
        for boundary in try await threadBoundaries(in: contextID)(database) {
            guard let range = boundary.range, let start = boundary.start else { continue }
            let offset = try await MessageRangeReader.count(
                in: contextID,
                range: .before(start),
                on: sql
            )
            let count = try await MessageRangeReader.count(in: contextID, range: range, on: sql)
            guard count > 0 else { continue }
            spans.append(KeepTalkingThreadSpan(boundary: boundary, offset: offset, count: count))
        }
        spans.sort { lhs, rhs in
            if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
            return lhs.count > rhs.count
        }
        return KeepTalkingThreadLayout(total: total, spans: spans)
    }

    /// The thread owning the row `key`, by `KeepTalkingThreadBoundary.owner`,
    /// with row counts consulted only when more than one thread contains it.
    @KeepTalkingOperation(.public)
    private static func owningThread(
        _ database: any Database,
        forKey key: KeepTalkingMessageKey,
        in contextID: UUID
    ) async throws -> KeepTalkingThreadBoundary? {
        let boundaries = try await threadBoundaries(in: contextID)(database)
        let containing = boundaries.filter { $0.range?.contains(key) ?? false }
        guard containing.count > 1 else {
            return containing.first
        }
        let sql = try MessageRangeReader.sql(database)
        var counts: [UUID: Int] = [:]
        for boundary in containing {
            guard let range = boundary.range else { continue }
            counts[boundary.threadID] = try await MessageRangeReader.count(
                in: contextID,
                range: range,
                on: sql
            )
        }
        return KeepTalkingThreadBoundary.owner(of: key, among: containing, counts: counts)
    }
}
