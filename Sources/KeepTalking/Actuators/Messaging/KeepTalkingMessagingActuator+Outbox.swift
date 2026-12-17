import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    /// Records the message as unsent, then sends everything unsent in its
    /// conversation, so it never overtakes an older one.
    @KeepTalkingOperation
    private static func sendThroughOutbox(
        _ kt: any KeepTalkingReceivingContext,
        _ message: KeepTalkingContextMessage,
        in context: KeepTalkingContext
    ) async throws {
        try await KeepTalkingOutboxEntry(contextMessage: message, context: context).create(on: kt.database)
        await drainOutbox()(kt)
    }

    /// One drain at a time per conversation. One asked for while another runs
    /// still gets its turn, since the room may have become ready meanwhile.
    @KeepTalkingOperation
    private static func drainOutbox(_ kt: any KeepTalkingReceivingContext) async {
        do {
            try await kt.outboxGate.run(for: kt.contextID) { try await sendUnsent(kt) }
        } catch {
            kt.onLog?("[outbox] drain stopped error=\(error.localizedDescription) — the rest is kept")
        }
    }

    private static func sendUnsent(_ kt: any KeepTalkingReceivingContext) async throws {
        let rows = try await KeepTalkingOutboxEntry.query(on: kt.database)
            .filter(\.$context.$id == kt.contextID)
            .sort(\.$createdAt, .ascending)
            .all()
        for row in rows {
            let messageID = row.$contextMessage.id
            do {
                try await sendStored(kt, messageID)
            } catch KeepTalkingTransportError.envelopeTooLarge(_, let bytes, let limit) {
                kt.onLog?(
                    "[outbox] dropping messageID=\(messageID.uuidString.lowercased()) bytes=\(bytes) limit=\(limit) — can never be sent"
                )
            }
            try await row.delete(on: kt.database)
        }
    }

    private static func sendStored(_ kt: any KeepTalkingReceivingContext, _ messageID: UUID) async throws {
        guard
            let message = try await KeepTalkingContextMessage.query(on: kt.database)
                .filter(\.$id == messageID)
                .with(\.$attachments)
                .first()
        else { return }
        try KeepTalkingTransferActuator.sendEnvelope(message)(kt)
        for attachment in message.attachments.sorted(by: { $0.sortIndex < $1.sortIndex }) {
            guard let dto = KeepTalkingContextAttachmentDTO(attachment) else { continue }
            try KeepTalkingTransferActuator.sendEnvelope(dto)(kt)
        }
    }
}
