import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    // MARK: - Enqueue / remove

    @KeepTalkingOperation
    private static func enqueueOutboxEntry(
        _ kt: KeepTalkingClientContext,
        contextMessage: KeepTalkingContextMessage,
        context: KeepTalkingContext
    ) async {
        do {
            let entry = try KeepTalkingOutboxEntry(
                contextMessage: contextMessage,
                context: context
            )
            try await entry.create(on: kt.localStore.database)
        } catch {
            kt.onLog?(
                "[outbox] failed enqueueing entry messageID=\((try? contextMessage.requireID().uuidString.lowercased()) ?? "?") error=\(error.localizedDescription)"
            )
        }
    }

    @KeepTalkingOperation
    private static func clearOutboxEntry(
        _ kt: KeepTalkingClientContext,
        contextMessageID: UUID
    ) async {
        do {
            try await KeepTalkingOutboxEntry.query(on: kt.localStore.database)
                .filter(\.$contextMessage.$id, .equal, contextMessageID)
                .delete()
        } catch {
            kt.onLog?(
                "[outbox] failed clearing entry messageID=\(contextMessageID.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
    }

    // MARK: - Drain

    @KeepTalkingOperation
    private static func drainOutbox(_ kt: KeepTalkingClientContext) async {
        let rows: [KeepTalkingOutboxEntry]
        do {
            rows = try await KeepTalkingOutboxEntry.query(on: kt.localStore.database)
                .sort(\.$createdAt, .ascending)
                .all()
        } catch {
            kt.onLog?("[outbox] drain query failed error=\(error.localizedDescription)")

            return
        }
        guard !rows.isEmpty else { return }
        kt.onLog?("[outbox] draining \(rows.count) entries")

        for row in rows {
            let messageID = row.$contextMessage.id
            do {
                try await redeliverOutboxEntry(kt, messageID: messageID)
                await clearOutboxEntry(contextMessageID: messageID)(kt)
            } catch let error as KeepTalkingTransportError {
                guard case .envelopeTooLarge(_, let bytes, let limit) = error else {
                    kt.onLog?(
                        "[outbox] drain paused messageID=\(messageID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )

                    return
                }
                kt.onLog?(
                    "[outbox] dropping undeliverable entry messageID=\(messageID.uuidString.lowercased()) bytes=\(bytes) limit=\(limit) — exceeds the envelope ceiling and cannot succeed on retry"
                )
                await clearOutboxEntry(contextMessageID: messageID)(kt)
            } catch {
                kt.onLog?(
                    "[outbox] redelivery failed messageID=\(messageID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    private static func redeliverOutboxEntry(
        _ kt: KeepTalkingClientContext,
        messageID: UUID
    ) async throws {
        guard
            let message = try await KeepTalkingContextMessage.find(
                messageID,
                on: kt.localStore.database
            )
        else {
            throw KeepTalkingOutboxError.messageNotFound(messageID)
        }
        try KeepTalkingTransferActuator.sendEnvelope(message)(kt)

        try await message.$attachments.load(on: kt.localStore.database)
        for attachment in message.attachments {
            guard let dto = KeepTalkingContextAttachmentDTO(attachment) else {
                continue
            }
            try KeepTalkingTransferActuator.sendEnvelope(dto)(kt)
        }
    }
}

/// Errors raised inside outbox redelivery. Surfaced only on log lines.
enum KeepTalkingOutboxError: Error, LocalizedError {
    case messageNotFound(UUID)

    var errorDescription: String? {
        switch self {
            case .messageNotFound(let id):
                return "Outbox referenced a missing message \(id.uuidString.lowercased())."
        }
    }
}
