import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    /// Runs `send`, keeping an outbox row for the message until it succeeds.
    @KeepTalkingOperation
    private static func sendThroughOutbox(
        _ kt: KeepTalkingClient,
        _ message: KeepTalkingContextMessage,
        in context: KeepTalkingContext,
        send: @escaping @Sendable () throws -> Void
    ) async {
        var id: UUID?
        do {
            let entry = try KeepTalkingOutboxEntry(contextMessage: message, context: context, state: .running)
            try await KeepTalkingQueueActuator.enqueue(entry)(kt)
            id = entry.id
        } catch {
            kt.onLog?("[outbox] failed enqueueing: \(error.localizedDescription)")
        }
        do {
            try send()
            guard let id else { return }
            try await KeepTalkingQueueActuator.finish(id, of: KeepTalkingOutboxEntry.self)(kt)
        } catch {
            if let id {
                _ = try? await KeepTalkingQueueActuator.move(
                    id, of: KeepTalkingOutboxEntry.self, from: [.running], to: .waiting
                )(kt)
            }
            kt.onLog?(
                "[outbox] not sent messageID=\(message.id?.uuidString.lowercased() ?? "?") error=\(error.localizedDescription) — kept"
            )
        }
    }

    // MARK: - Drain

    @KeepTalkingOperation
    private static func drainOutbox(_ kt: any KeepTalkingReceivingContext) async {
        let rows: [KeepTalkingOutboxEntry]
        do {
            rows = try await KeepTalkingOutboxEntry.query(on: kt.database)
                .filter(\.$context.$id == kt.contextID)
                .filter(\.$state == .waiting)
                .sort(\.$createdAt, .ascending)
                .all()
        } catch {
            kt.onLog?("[outbox] drain query failed error=\(error.localizedDescription)")

            return
        }
        guard !rows.isEmpty else { return }
        kt.onLog?("[outbox] draining \(rows.count) entries")

        for row in rows {
            guard let id = row.id,
                (try? await KeepTalkingQueueActuator.move(
                    id, of: KeepTalkingOutboxEntry.self, from: [.waiting], to: .running
                )(kt)) != nil
            else { continue }
            let messageID = row.$contextMessage.id
            do {
                try await redeliverOutboxEntry(kt, messageID: messageID)
                try await KeepTalkingQueueActuator.finish(id, of: KeepTalkingOutboxEntry.self)(kt)
            } catch let error as KeepTalkingTransportError {
                guard case .envelopeTooLarge(_, let bytes, let limit) = error else {
                    _ = try? await KeepTalkingQueueActuator.move(
                        id, of: KeepTalkingOutboxEntry.self, from: [.running], to: .waiting
                    )(kt)
                    kt.onLog?(
                        "[outbox] drain paused messageID=\(messageID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )

                    return
                }
                kt.onLog?(
                    "[outbox] dropping undeliverable entry messageID=\(messageID.uuidString.lowercased()) bytes=\(bytes) limit=\(limit) — exceeds the envelope ceiling and cannot succeed on retry"
                )
                _ = try? await KeepTalkingQueueActuator.finish(id, of: KeepTalkingOutboxEntry.self)(kt)
            } catch {
                _ = try? await KeepTalkingQueueActuator.move(
                    id, of: KeepTalkingOutboxEntry.self, from: [.running], to: .waiting
                )(kt)
                kt.onLog?(
                    "[outbox] redelivery failed messageID=\(messageID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    private static func redeliverOutboxEntry(
        _ kt: any KeepTalkingReceivingContext,
        messageID: UUID
    ) async throws {
        guard
            let message = try await KeepTalkingContextMessage.find(
                messageID,
                on: kt.database
            )
        else {
            throw KeepTalkingOutboxError.messageNotFound(messageID)
        }
        try KeepTalkingTransferActuator.sendEnvelope(message)(kt)

        try await message.$attachments.load(on: kt.database)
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
