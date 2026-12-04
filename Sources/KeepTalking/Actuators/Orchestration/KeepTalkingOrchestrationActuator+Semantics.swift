import Crypto
import FluentKit
import Foundation

/// Semantic indexing, document generation, and retrieval across threads.
extension KeepTalkingOrchestrationActuator {
    /// Re-indexes all threads for `contextID` and prunes any store entries that no
    /// longer correspond to a known thread. Fire-and-forget.
    @KeepTalkingOperation(.public)
    private static func autoEmbedContext(
        _ database: any Database,
        _ contextID: UUID,
        semanticStore: any KeepTalkingSemanticStore
    ) {
        Task(priority: .background) {
            try? await reconcileContextThreads(contextID, semanticStore: semanticStore)(database)
        }
    }

    /// Removes a single thread from the semantic store. Fire-and-forget.
    public static func autoDeindex(
        _ threadID: UUID,
        semanticStore: any KeepTalkingSemanticStore
    ) {
        Task(priority: .background) {
            try? await semanticStore.removeThread(id: threadID)
        }
    }

    /// Reconciles one context from its current persisted thread rows.
    @KeepTalkingOperation(.public)
    private static func reconcileContextThreads(
        _ database: any Database,
        _ contextID: UUID,
        semanticStore: any KeepTalkingSemanticStore,
        onProgress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil
    ) async throws {
        try await withDatabase(database, lane: .background) { database in
            SemanticIndexTrace.info("context reconcile started context=\(contextID)")
            let contextThreads = try await KeepTalkingThread.query(on: database)
                .filter(\.$context.$id == contextID)
                .all()
            let knownIDs = Set(
                try await KeepTalkingThread.query(on: database).all().compactMap(\.id)
            )
            try await reconcile(
                database,
                contextThreads,
                knownIDs: knownIDs,
                semanticStore: semanticStore,
                label: "context reconcile",
                onProgress: onProgress
            )
            SemanticIndexTrace.info("context reconcile completed context=\(contextID)")
        }
    }

    /// Reconciles the whole index in a single pass: one thread query, one read of
    /// the index, then a digest-guarded rebuild of every thread across every context.
    @KeepTalkingOperation(.public)
    private static func reconcileAllThreads(
        _ database: any Database,
        semanticStore: any KeepTalkingSemanticStore,
        onProgress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil
    ) async throws {
        try await withDatabase(database, lane: .background) { database in
            SemanticIndexTrace.info("index reconcile started")
            let allThreads = try await KeepTalkingThread.query(on: database).all()
            let knownIDs = Set(allThreads.compactMap(\.id))
            try await reconcile(
                database,
                allThreads,
                knownIDs: knownIDs,
                semanticStore: semanticStore,
                label: "index reconcile",
                onProgress: onProgress
            )
            SemanticIndexTrace.info("index reconcile completed threads=\(allThreads.count)")
        }
    }

    private static func reconcile(
        _ database: any Database,
        _ threads: [KeepTalkingThread],
        knownIDs: Set<UUID>,
        semanticStore: any KeepTalkingSemanticStore,
        label: String,
        onProgress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)?
    ) async throws {
        let indexed = try await semanticStore.allDocuments()
        let indexedTextByID = Dictionary(
            indexed.map { ($0.id, $0.text) },
            uniquingKeysWith: { _, latest in latest }
        )
        var firstFailure: (any Error)?
        var completed = 0
        let total = threads.count

        for staleID in Set(indexedTextByID.keys).subtracting(knownIDs) {
            do {
                SemanticIndexTrace.info("\(label) remove stale id=\(staleID)")
                try await semanticStore.removeThread(id: staleID)
            } catch {
                firstFailure = firstFailure ?? error
                SemanticIndexTrace.error(
                    "\(label) remove failed id=\(staleID) error=\(error)"
                )
            }
        }

        for thread in threads {
            guard let threadID = thread.id else { continue }
            do {
                let text = try await threadDocumentText(for: thread)(database)
                let digest = semanticDocumentDigest(for: text)
                let indexedText = indexedTextByID[threadID]
                if thread.semanticDocumentDigest != digest || indexedText != text {
                    if !isIndexable(text) {
                        if indexedText != nil {
                            SemanticIndexTrace.info(
                                "\(label) remove unindexable id=\(threadID) characters=\(text.count)"
                            )
                            try await semanticStore.removeThread(id: threadID)
                        }
                    } else if indexedText == text {
                        SemanticIndexTrace.info("\(label) repair marker id=\(threadID)")
                    } else if indexedText != nil {
                        SemanticIndexTrace.info(
                            "\(label) update id=\(threadID) characters=\(text.count)"
                        )
                        try await semanticStore.updateThread(id: threadID, text: text)
                    } else {
                        SemanticIndexTrace.info(
                            "\(label) index id=\(threadID) characters=\(text.count)"
                        )
                        try await semanticStore.indexThread(id: threadID, text: text)
                    }
                    try await recordSemanticDocumentDigest(
                        database,
                        digest,
                        for: threadID
                    )
                }
            } catch {
                firstFailure = firstFailure ?? error
                SemanticIndexTrace.error(
                    "\(label) document failed id=\(threadID) error=\(error)"
                )
            }
            completed += 1
            await onProgress?(completed, total)
        }

        if let firstFailure {
            SemanticIndexTrace.error("\(label) incomplete error=\(firstFailure)")
            throw firstFailure
        }
    }

    /// Reconciles the entire semantic index against the thread store across all
    /// contexts without trusting stored digests.
    @KeepTalkingOperation(.public)
    private static func reindexAllThreads(
        _ database: any Database,
        semanticStore: any KeepTalkingSemanticStore,
        onProgress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil
    ) async throws {
        SemanticIndexTrace.info("manual reindex database read started")
        let allThreads = try await KeepTalkingThread.query(on: database).all()
        let knownIDs = Set(allThreads.compactMap(\.id))
        SemanticIndexTrace.info("manual reindex database read completed threads=\(allThreads.count)")

        let indexed = try await semanticStore.allDocuments()
        let indexedIDs = Set(indexed.map(\.id))
        let staleIDs = indexedIDs.subtracting(knownIDs)
        SemanticIndexTrace.info(
            "manual reindex index read completed indexed=\(indexed.count) stale=\(staleIDs.count)"
        )

        for staleID in staleIDs {
            SemanticIndexTrace.info("manual reindex remove id=\(staleID)")
            try await semanticStore.removeThread(id: staleID)
        }

        let total = allThreads.count
        var completed = 0
        for thread in allThreads {
            completed += 1
            if let threadID = thread.id {
                let text = try await threadDocumentText(for: thread)(database)
                let digest = semanticDocumentDigest(for: text)
                if isIndexable(text) {
                    let action = indexedIDs.contains(threadID) ? "update" : "index"
                    SemanticIndexTrace.info(
                        "manual reindex \(action) id=\(threadID) characters=\(text.count) progress=\(completed)/\(total)"
                    )
                    if indexedIDs.contains(threadID) {
                        try await semanticStore.updateThread(id: threadID, text: text)
                    } else {
                        try await semanticStore.indexThread(id: threadID, text: text)
                    }
                } else {
                    SemanticIndexTrace.info(
                        "manual reindex skipped unindexable id=\(threadID) characters=\(text.count) progress=\(completed)/\(total)"
                    )
                    if indexedIDs.contains(threadID) {
                        try await semanticStore.removeThread(id: threadID)
                    }
                }
                try await recordSemanticDocumentDigest(
                    database,
                    digest,
                    for: threadID
                )
            }
            await Task.yield()
            await onProgress?(completed, total)
        }
        SemanticIndexTrace.info("manual reindex completed total=\(total)")
    }

    /// Builds the indexable text content for a thread.
    @KeepTalkingOperation(.public)
    private static func threadDocumentText(
        _ database: any Database,
        for thread: KeepTalkingThread
    ) async throws -> String {
        let contextID = thread.$context.id
        let topic = normalizedDocumentSummary(for: thread)

        let boundaryIDs = [thread.$startMessage.id, thread.$endMessage.id].compactMap { $0 }
        let keys = try await KeepTalkingMessagingActuator.messageKeys(
            for: boundaryIDs,
            in: contextID
        )(database)
        guard
            let threadID = thread.id,
            let range = KeepTalkingThreadBoundary(
                threadID: threadID,
                state: thread.state,
                createdAt: thread.createdAt,
                start: thread.$startMessage.id.flatMap { keys[$0] },
                end: thread.$endMessage.id.flatMap { keys[$0] }
            ).range
        else {
            return ""
        }

        let chitterSet = Set(thread.chitterChatter)

        var budget = Double(KeepTalkingSemantics.documentTokenBudget)
        var selected: [String] = []
        var cursor = range
        pages: while budget > 0 {
            let page = try await KeepTalkingMessagingActuator.messagePage(
                in: contextID,
                range: cursor,
                direction: .backward,
                limit: KeepTalkingSemantics.documentPageSize,
                attachments: .none
            )(database)
            for message in page.messages.reversed() {
                guard budget > 0 else { break pages }
                if let messageID = message.id, chitterSet.contains(messageID) { continue }
                guard message.type == .message else { continue }
                let content = message.content
                let cost = estimatedTokenCount(of: content)
                if cost <= budget {
                    selected.append(content)
                    budget -= cost + 0.25
                } else {
                    let (tail, spent) = truncated(
                        String(content.reversed()),
                        toTokens: budget
                    )
                    selected.append(String(tail.reversed()))
                    budget -= spent
                }
            }
            guard page.hasMore, let first = page.firstKey else { break }
            cursor = cursor.before(first)
        }
        let messageText = selected.reversed().joined(separator: "\n")

        let attachments = try await threadAttachments(database, in: contextID, range: range)

        let attachmentText: String
        if attachments.isEmpty {
            attachmentText = ""
        } else {
            let attachmentLines = attachments.map { attachment in
                attachmentMetadataLine(attachment)
            }
            attachmentText = "[Attachments]\n" + attachmentLines.joined(separator: "\n")
        }

        let body = [messageText, attachmentText]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        if let topic {
            guard !body.isEmpty else { return topic }
            return "Topic: \(topic)\n\n" + body
        }

        return body
    }

    private static func estimatedTokenCost(of character: Character) -> Double {
        guard let scalar = character.unicodeScalars.first else { return 0.25 }
        switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF:
                return 1.0
            default:
                return 0.25
        }
    }

    private static func estimatedTokenCount(of text: some StringProtocol) -> Double {
        text.reduce(0) { $0 + estimatedTokenCost(of: $1) }
    }

    private static func truncated(
        _ text: some StringProtocol,
        toTokens budget: Double
    ) -> (text: String, tokens: Double) {
        var spent: Double = 0
        var kept = String()
        for character in text {
            let cost = estimatedTokenCost(of: character)
            if spent + cost > budget { break }
            spent += cost
            kept.append(character)
        }
        return (kept, spent)
    }

    private static func threadAttachments(
        _ database: any Database,
        in contextID: UUID,
        range: KeepTalkingMessageRange
    ) async throws -> [KeepTalkingContextAttachment] {
        var parentIDs: [UUID] = []
        var cursor = range
        while true {
            let keys = try await KeepTalkingMessagingActuator.messageKeys(
                in: contextID,
                range: cursor,
                direction: .forward,
                limit: MessageRangeReader.idChunk
            )(database)
            parentIDs += keys.map(\.id)
            guard keys.count == MessageRangeReader.idChunk, let last = keys.last else { break }
            cursor = cursor.after(last)
        }
        var attachments: [KeepTalkingContextAttachment] = []
        for start in stride(from: 0, to: parentIDs.count, by: MessageRangeReader.idChunk) {
            let chunk = parentIDs[start..<min(start + MessageRangeReader.idChunk, parentIDs.count)]
            attachments += try await KeepTalkingContextAttachment.query(on: database)
                .filter(\.$context.$id == contextID)
                .filter(\.$parentMessage.$id ~~ chunk.map { Optional($0) })
                .all()
        }
        return attachments.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            if lhs.sortIndex != rhs.sortIndex { return lhs.sortIndex < rhs.sortIndex }
            return (lhs.id?.uuidString ?? "") < (rhs.id?.uuidString ?? "")
        }
    }

    private static func normalizedDocumentSummary(for thread: KeepTalkingThread) -> String? {
        guard let summary = thread.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
            !summary.isEmpty
        else {
            return nil
        }
        return summary
    }

    private static func isIndexable(_ text: String) -> Bool {
        estimatedTokenCount(of: text.filter { !$0.isWhitespace })
            >= Double(KeepTalkingSemantics.minimumDocumentTokens)
    }

    private static func semanticDocumentDigest(for text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    private static func recordSemanticDocumentDigest(
        _ database: any Database,
        _ digest: String,
        for threadID: UUID
    ) async throws {
        try await KeepTalkingThread.query(on: database)
            .filter(\.$id == threadID)
            .set(\.$semanticDocumentDigest, to: digest)
            .update()
    }

    private static func attachmentMetadataLine(
        _ attachment: KeepTalkingContextAttachment
    ) -> String {
        var parts = ["\(attachment.filename) (\(attachment.mimeType))"]
        if let desc = attachment.metadata.imageDescription,
            !desc.isEmpty
        {
            parts.append("description: \(desc)")
        }
        if let preview = attachment.metadata.textPreview,
            !preview.isEmpty
        {
            let truncated =
                preview.count > 200
                ? String(preview.prefix(200)) + "…" : preview
            parts.append("preview: \(truncated)")
        }
        if !attachment.metadata.tags.isEmpty {
            parts.append(
                "tags: \(attachment.metadata.tags.joined(separator: ", "))")
        }
        return "- " + parts.joined(separator: " | ")
    }
}
