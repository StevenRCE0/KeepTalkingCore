import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    @KeepTalkingOperation(.public)
    private static func threads(
        _ kt: any KeepTalkingReceivingContext,
        for contextID: UUID
    ) async throws -> [KeepTalkingThread] {
        try await KeepTalkingThread.query(on: kt.database)
            .filter(\.$context.$id == contextID)
            .sort(\.$createdAt)
            .all()
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func ensureContextMainThread(
        _ kt: any KeepTalkingReceivingContext,
        for contextID: UUID
    ) async throws -> KeepTalkingThread {
        let db = kt.database
        let live = try await liveRows(db, in: contextID)
        if live.count == 1, live[0].$startMessage.id != nil {
            return live[0]
        }
        let holdsMessages =
            try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$context.$id == contextID)
            .count() > 0
        if holdsMessages {
            try await applyLocalTurningPointMarkThreading(in: contextID)(kt)
            if let derived = try await liveRows(db, in: contextID).first {
                return derived
            }
        }

        return try await kt.threadingGate.run(for: contextID) { [db] in
            if let held = try await liveRows(db, in: contextID).first {
                return held
            }
            guard let context = try await KeepTalkingContext.find(contextID, on: db) else {
                throw KeepTalkingClientError.missingContext(contextID)
            }
            let thread = KeepTalkingThread(
                context: context,
                startMessage: nil,
                endMessage: nil,
                state: .contextMain
            )
            try await thread.save(on: db)

            return thread
        }
    }

    @KeepTalkingOperation
    private static func adoptHeldLiveThreadIfNeeded(
        _ kt: any KeepTalkingReceivingContext,
        in contextID: UUID
    ) async throws {
        let held = try await KeepTalkingThread.query(on: kt.database)
            .filter(\.$context.$id == contextID)
            .filter(\.$state == .contextMain)
            .filter(\.$startMessage.$id == nil)
            .count()
        guard held > 0 else { return }
        try await applyLocalTurningPointMarkThreading(in: contextID)(kt)
    }

    private static func liveRows(
        _ db: any Database,
        in contextID: UUID
    ) async throws -> [KeepTalkingThread] {
        try await KeepTalkingThread.query(on: db)
            .filter(\.$context.$id == contextID)
            .filter(\.$state == .contextMain)
            .sort(\.$createdAt)
            .all()
    }

    /// The thread that owns `messageID`.
    @KeepTalkingOperation(.public)
    private static func owningThread(
        _ kt: any KeepTalkingReceivingContext,
        for messageID: UUID,
        in contextID: UUID
    ) async throws -> KeepTalkingThread? {
        let db = kt.database
        guard
            let key = try await KeepTalkingMessagingActuator.messageKeys(
                for: [messageID],
                in: contextID
            )(db)[messageID],
            let boundary = try await KeepTalkingMessagingActuator.owningThread(
                forKey: key,
                in: contextID
            )(db)
        else {
            return nil
        }

        return try await KeepTalkingThread.find(boundary.threadID, on: db)
    }

    /// Toggles chitter-chatter status for a message within its thread.
    @KeepTalkingOperation(.public)
    private static func toggleChitterChatter(
        _ kt: any KeepTalkingReceivingContext,
        messageID: UUID,
        in threadID: UUID
    ) async throws {
        let db = kt.database
        guard let thread = try await KeepTalkingThread.find(threadID, on: db) else {
            return
        }
        if let index = thread.chitterChatter.firstIndex(of: messageID) {
            thread.chitterChatter.remove(at: index)
        } else {
            thread.chitterChatter.append(messageID)
        }
        try await thread.save(on: db)
        kt.signals.threadChanges.send(thread.$context.id)
    }

    /// Explicitly marks or unmarks a message as chitter-chatter.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func setChitterChatter(
        _ kt: any KeepTalkingReceivingContext,
        messageID: UUID,
        in contextID: UUID,
        marked: Bool
    ) async throws -> Bool {
        let db = kt.database
        guard let key = try await messageKeys(for: [messageID], in: contextID)(db)[messageID],
            let boundary = try await owningThread(forKey: key, in: contextID)(db),
            let thread = try await KeepTalkingThread.find(boundary.threadID, on: db)
        else {
            return false
        }
        let isMarked = thread.chitterChatter.contains(messageID)
        guard isMarked != marked else { return true }
        if marked {
            thread.chitterChatter.append(messageID)
        } else {
            thread.chitterChatter.removeAll { $0 == messageID }
        }
        try await thread.save(on: kt.database)
        kt.signals.threadChanges.send(contextID)

        return true
    }

    @KeepTalkingOperation(.public)
    private static func archiveThread(
        _ kt: any KeepTalkingReceivingContext,
        _ threadID: UUID
    ) async throws {
        let db = kt.database
        guard let thread = try await KeepTalkingThread.find(threadID, on: db) else {
            return
        }
        thread.state = .archived
        try await thread.save(on: db)
        kt.signals.threadChanges.send(thread.$context.id)
        await KeepTalkingWorkspaceActuator.sealThreadWorkspace(threadID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func deleteThread(
        _ kt: KeepTalkingClient,
        _ threadID: UUID
    ) async throws {
        guard
            let thread = try await KeepTalkingThread.find(
                threadID,
                on: kt.database
            ),
            let startID = thread.$startMessage.id
        else {
            return
        }
        let contextID = thread.$context.id
        let threading = try await turningPointThreading(in: contextID)(kt)
        guard let start = threading.position[startID], start == 0 else {
            try await removeTurningPoint(at: startID, in: contextID)(kt)

            return
        }
        guard
            let next = threading.boundaries.first,
            let nextID = threading.messages[next].id
        else {
            return
        }
        try await moveTurningPoint(from: nextID, to: startID, in: contextID)(kt)
    }

    // MARK: - Turning points made by hand

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func markTurningPoint(
        _ kt: KeepTalkingClient,
        at messageID: UUID,
        previousTopicName: String? = nil,
        currentTopicName: String? = nil,
        in contextID: UUID
    ) async throws -> Bool {
        let threading = try await turningPointThreading(in: contextID)(kt)
        guard
            let index = threading.position[messageID],
            index > 0,
            !threading.boundaries.contains(index)
        else {
            return false
        }
        guard
            let context = try await KeepTalkingContext.find(
                contextID,
                on: kt.database
            )
        else {
            throw KeepTalkingClientError.missingContext(contextID)
        }
        try await storeContextMark(
            .markTurningPoint(
                messageID: messageID,
                previousTopicName: previousTopicName,
                currentTopicName: currentTopicName ?? ""
            ),
            in: context
        )(kt)
        try await applyLocalTurningPointMarkThreading(in: contextID)(kt)

        return true
    }

    @KeepTalkingOperation(.public)
    private static func removeTurningPoint(
        _ kt: KeepTalkingClient,
        at messageID: UUID,
        in contextID: UUID
    ) async throws {
        let threading = try await turningPointThreading(in: contextID)(kt)
        let markIDs =
            threading.position[messageID].flatMap { threading.openings[$0]?.markIDs } ?? []
        guard !markIDs.isEmpty else {
            try await applyLocalTurningPointMarkThreading(in: contextID)(kt)

            return
        }
        try await deleteMessages(markIDs, in: contextID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func moveTurningPoint(
        _ kt: KeepTalkingClient,
        from messageID: UUID,
        to newMessageID: UUID,
        in contextID: UUID
    ) async throws {
        guard messageID != newMessageID else { return }
        let db = kt.database
        let threading = try await turningPointThreading(in: contextID)(kt)
        guard
            let from = threading.position[messageID],
            let to = threading.position[newMessageID],
            from > 0,
            let opening = threading.openings[from]
        else {
            return
        }
        guard let context = try await KeepTalkingContext.find(contextID, on: db) else {
            throw KeepTalkingClientError.missingContext(contextID)
        }

        let displaced = threading.openings[to]
        try await storeContextMark(
            .markTurningPoint(
                messageID: newMessageID,
                previousTopicName: displaced.map(\.previous) ?? opening.previous,
                currentTopicName: opening.current ?? ""
            ),
            in: context
        )(kt)
        let rows = try await threads(for: contextID)(kt)
        for row in rows where row.$startMessage.id == newMessageID {
            if let id = row.id {
                await KeepTalkingWorkspaceActuator.sealThreadWorkspace(id)(kt)
            }
            try await row.delete(on: db)
        }
        for row in rows where row.$startMessage.id == messageID {
            row.$startMessage.id = newMessageID
            try await row.save(on: db)
        }
        try await deleteMessages(
            opening.markIDs + (displaced?.markIDs ?? []),
            in: contextID
        )(kt)
    }

    // MARK: - Deriving threads from turning points
}
