import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    @discardableResult
    @KeepTalkingOperation
    private static func storeContextMark(
        _ kt: KeepTalkingClientContext,
        _ type: KeepTalkingContextMessage.MessageType,
        in context: KeepTalkingContext
    ) async throws -> Bool {
        let database = kt.localStore.database
        let contextID = try context.requireID()
        if case .markChitterChatter(let targetMessageID) = type {
            let existing = try await KeepTalkingContextMessage.query(on: database)
                .filter(\.$context.$id == contextID)
                .all()
            let alreadyMarked = existing.contains { message in
                if case .markChitterChatter(let id) = message.type { return id == targetMessageID }

                return false
            }
            if alreadyMarked { return false }
        }

        let mark = KeepTalkingContextMessage(
            context: context,
            sender: .node(node: kt.config.node),
            content: "",
            type: type
        )
        try await mark.save(on: database)

        return true
    }

    @KeepTalkingOperation
    private static func consumePendingMarks(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws {
        try await kt.threadingGate.run(for: contextID) { [client = kt.client] in
            try await withKeepTalkingClient(client.context) { kt in
                try await consumeMarks(kt, in: contextID)
            }
        }
    }

    private static func consumeMarks(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws {
        let db = kt.localStore.database

        guard let context = try await KeepTalkingContext.find(contextID, on: db) else {
            return
        }
        let consumed = Set(context.consumedMarks ?? [])

        let allMessages = try await KeepTalkingContextMessage.query(on: db)
            .filter(\.$context.$id == contextID)
            .sort(\.$timestamp)
            .all()

        var newlyConsumed: [UUID] = []

        let pendingChitterChatter =
            allMessages
            .filter { message in
                guard let id = message.id, !consumed.contains(id) else { return false }
                if case .markChitterChatter = message.type { return true }
                return false
            }
            .sorted {
                if $0.timestamp != $1.timestamp {
                    return $0.timestamp < $1.timestamp
                }
                return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
            }

        for mark in pendingChitterChatter {
            guard
                let markID = mark.id,
                case .markChitterChatter(let messageID) = mark.type
            else {
                continue
            }
            do {
                guard
                    try await setChitterChatter(
                        messageID: messageID,
                        in: contextID,
                        marked: true
                    )(kt)
                else {
                    continue
                }
                newlyConsumed.append(markID)
            } catch {
                kt.onLog?(
                    "[marks] failed to consume mark=\(markID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }

        guard !newlyConsumed.isEmpty else { return }

        context.consumedMarks = (context.consumedMarks ?? []) + newlyConsumed
        try await context.save(on: db)
        kt.signals.threadChanges.send(contextID)
        kt.signals.semanticIndexReconciliations.send(contextID)
    }
}
