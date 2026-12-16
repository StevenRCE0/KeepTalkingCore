import AIProxy
import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct InlinePromptAttachmentTests {
    @Test("prepared prompt attachments survive source file deletion")
    func preparedPromptAttachmentsSurviveSourceDeletion() async throws {
        let client = makeClient(localStore: try await KeepTalkingInMemoryStore.make())
        let fileURL = try makeTemporaryFile(
            named: "inline-note.txt",
            contents: "snapshot-content"
        )
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await withKeepTalkingClient(client) { kt in
            let prepared = try await KeepTalkingMessagingActuator.prepareLocalAttachments(
                [
                    KeepTalkingLocalAttachmentInput(sourceURL: fileURL)
                ]
            )(kt)
            try FileManager.default.removeItem(at: fileURL)

            let message = try await KeepTalkingOrchestrationActuator.currentPromptUserMessage(
                prompt: "Inspect this file",
                attachments: prepared
            )(kt)

            let text = try #require(userText(from: message))
            #expect(text.contains("snapshot-content"))
            #expect(text.contains("inline-note.txt"))
        }
    }

    @Test("prepared prompt attachments reuse normal context attachment persistence")
    func preparedPromptAttachmentsPersistAsContextAttachments() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let client = makeClient(localStore: localStore)
        let context = KeepTalkingContext(
            id: UUID(uuidString: "F0000000-0000-0000-0000-000000000021")!
        )
        try await context.save(on: localStore.database)

        let sender = KeepTalkingContextMessage.Sender.node(
            node: UUID(uuidString: "A0000000-0000-0000-0000-000000000021")!
        )
        let message = KeepTalkingContextMessage(
            id: UUID(uuidString: "B0000000-0000-0000-0000-000000000021")!,
            context: context,
            sender: sender,
            content: "@AI inspect the attachment"
        )
        try await message.save(on: localStore.database)

        let fileURL = try makeTemporaryFile(
            named: "persisted.txt",
            contents: "persist-me"
        )
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await withKeepTalkingClient(client) { kt in
            let prepared = try await KeepTalkingMessagingActuator.prepareLocalAttachments(
                [
                    KeepTalkingLocalAttachmentInput(sourceURL: fileURL)
                ]
            )(kt)
            let saved = try await KeepTalkingMessagingActuator.persistOutgoingAttachments(
                prepared,
                in: context,
                parentMessage: message,
                sender: sender
            )(kt)

            let attachment = try #require(saved.first)
            #expect(saved.count == 1)
            #expect(attachment.$parentMessage.id == message.id)
            #expect(attachment.filename == "persisted.txt")
            #expect(attachment.byteCount == "persist-me".utf8.count)
            #expect(attachment.metadata.textPreview == "persist-me")
        }
    }

    // Required, not defaulted: a default argument cannot await, and building a
    // store is async now.
    private func makeClient(
        localStore: any KeepTalkingLocalStore
    ) -> KeepTalkingClient {
        KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(uuidString: "F0000000-0000-0000-0000-000000000001")!,
                node: UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!
            ),
            identity: KeepTalkingIdentity(
                node: UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!, localStore: localStore),
            transport: .unavailable
        )
    }

    private func makeTemporaryFile(
        named filename: String,
        contents: String
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let fileURL = directory.appendingPathComponent(filename)
        guard let data = contents.data(using: .utf8) else {
            fatalError("Failed to encode temporary file contents.")
        }
        try data.write(to: fileURL)
        return fileURL
    }

    private func userText(from message: AIMessage) -> String? {
        guard message.role == .user, let content = message.content else {
            return nil
        }

        switch content {
            case .text(let value):
                return value
            case .parts(let parts):
                return parts.compactMap { part in
                    switch part {
                        case .text(let value):
                            return value
                        case .imageURL:
                            return nil
                        case .inputAudio:
                            return nil
                    }
                }
                .joined(separator: "\n")
        }
    }
}
