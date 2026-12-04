import AIProxy
import FluentKit
import Foundation

extension KeepTalkingOrchestrationActuator {

    // MARK: - Decay constants

    static let contextMainDecayLambda: Double = 0.015

    static let storedThreadDecayLambda: Double = 0.03

    static let contextMainMessageBudget: Int = 80

    static let storedTotalMessageBudget: Int = 100

    // MARK: - Context transcript

    /// Loads threads + messages for `context` and applies decay-weighted selection,
    /// returning the raw grouped result for use by both the metadata formatter and the
    /// message-list builder.
    @KeepTalkingOperation
    private static func loadContextSelection(
        _ kt: KeepTalkingClientContext,
        contextID: UUID
    ) async throws -> (
        allMessages: [KeepTalkingContextMessage],
        threadedSegments: [(thread: KeepTalkingThread, messages: [KeepTalkingContextMessage])],
        selected: [(thread: KeepTalkingThread?, messages: [KeepTalkingContextMessage])]
    ) {
        let threads = try await KeepTalkingThread.query(on: kt.localStore.database)
            .filter(\.$context.$id, .equal, contextID)
            .all()

        let allMessages = try await KeepTalkingContextMessage.query(
            on: kt.localStore.database
        )
        .filter(\.$context.$id, .equal, contextID)
        .all()
        .sortedForSync()

        let threadedSegments = buildThreadedSegments(
            threads: threads,
            allMessages: allMessages
        )

        let selected: [(thread: KeepTalkingThread?, messages: [KeepTalkingContextMessage])]
        if threadedSegments.isEmpty {
            let recent = Array(allMessages.suffix(30))
            selected = [(thread: nil, messages: recent)]
        } else {
            selected = decayWeightedSelection(segments: threadedSegments)
        }

        return (allMessages: allMessages, threadedSegments: threadedSegments, selected: selected)
    }

    /// Returns metadata-only context string (thread map, node names, attachments, action stubs).
    /// Conversation messages are excluded — use `agentContextMessages` for those.
    @KeepTalkingOperation
    private static func agentContextTranscript(
        _ kt: KeepTalkingClientContext,
        _ context: KeepTalkingContext,
        actionStubs: [KeepTalkingActionStub],
        remoteActionCreationEntries: [KeepTalkingActionCreationCatalogEntry] = []
    ) async throws -> String {
        let parts = try await agentContextTranscriptParts(
            context,
            actionStubs: actionStubs,
            remoteActionCreationEntries: remoteActionCreationEntries
        )(kt)
        return [parts.perTurn, parts.stable].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The context transcript split by how often it changes: `stable` (the
    /// action catalog and action-creation peers) moves only when actions or
    /// grants do; `perTurn` (thread map, node names, attachments, voice
    /// transcripts) can move every turn. The legacy layout renders both in the
    /// system prompt, per-turn first; the orchestrated one keeps `stable` there
    /// and sends `perTurn` in the trailing turn-context row.
    ///
    /// `threadMap` overrides the legacy decay-selection thread map; `nodeMessages`
    /// overrides the messages node names are collected from.
    @KeepTalkingOperation
    private static func agentContextTranscriptParts(
        _ kt: KeepTalkingClientContext,
        _ context: KeepTalkingContext,
        actionStubs: [KeepTalkingActionStub],
        remoteActionCreationEntries: [KeepTalkingActionCreationCatalogEntry] = [],
        threadMap: String? = nil,
        nodeIDs: Set<UUID>? = nil
    ) async throws -> (stable: String, perTurn: String) {
        guard let contextID = context.id else {
            return ("", "")
        }
        let aliasLookup = try await KeepTalkingNodesActuator.aliasLookup()(kt.localStore.database).scoped(to: contextID)

        let threadMapSummary: String
        let allSelectedMessages: [KeepTalkingContextMessage]
        if let threadMap {
            threadMapSummary = threadMap
            allSelectedMessages = []
        } else {
            let (_, threadedSegments, selectedMessages) = try await loadContextSelection(
                contextID: contextID
            )(kt)
            threadMapSummary = renderThreadMapSummary(
                segments: threadedSegments,
                aliasLookup: aliasLookup
            )
            allSelectedMessages = selectedMessages.flatMap(\.messages)
        }

        let attachmentCount = try await KeepTalkingContextAttachment.query(
            on: kt.localStore.database
        )
        .filter(\.$context.$id, .equal, contextID)
        .count()
        let recentAttachmentNames = try await KeepTalkingContextAttachment.query(
            on: kt.localStore.database
        )
        .filter(\.$context.$id, .equal, contextID)
        .sort(\.$createdAt, .descending)
        .sort(\.$sortIndex, .descending)
        .limit(8)
        .all()
        .map(\.filename)
        .reversed()

        let attachmentSummary: String
        if attachmentCount > 0 {
            let preview = previewList(Array(recentAttachmentNames), maxItems: 8)
            attachmentSummary = """
                Context attachments: \(attachmentCount)
                Recent attachment names: \(preview)
                Use \(Self.contextAttachmentListingToolFunctionName) for the full inventory and \(Self.resourceReadToolFunctionName) to inspect one.
                """
        } else {
            attachmentSummary = ""
        }

        let transcriptSessions =
            (try? await KeepTalkingVoiceActuator.voiceTranscriptSessionSummaries(
                in: contextID
            )(kt.localStore.database))
            ?? []
        let voiceTranscriptSummary: String
        if !transcriptSessions.isEmpty {
            let transcriptDate = DateFormatter()
            transcriptDate.dateStyle = .medium
            transcriptDate.timeStyle = .short
            let names = transcriptSessions.prefix(5).map {
                "Voice call transcript — \(transcriptDate.string(from: $0.firstAt)) (\($0.lineCount) lines)"
            }
            voiceTranscriptSummary = """
                Voice call transcripts: \(transcriptSessions.count)
                Recent: \(previewList(Array(names), maxItems: 5))
                Each is a virtual attachment whose attachment_id is the call's session id — list them with \(Self.contextAttachmentListingToolFunctionName) and read one with \(Self.resourceReadToolFunctionName) (it resolves the live transcript from the database).
                """
        } else {
            voiceTranscriptSummary = ""
        }

        let nodeNameSummary = renderNodeNameSummary(
            nodeIDs: nodeIDs ?? Self.senderNodeIDs(allSelectedMessages),
            aliasLookup: aliasLookup
        )(kt)
        let actionNodeSummary = renderActionNodeSummary(actionStubs, aliasLookup: aliasLookup)
        let actionCreationPeerSummary = renderActionCreationPeerSummary(
            remoteActionCreationEntries,
            aliasLookup: aliasLookup
        )(kt)

        let perTurn = [threadMapSummary, nodeNameSummary, attachmentSummary, voiceTranscriptSummary]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let stable = [actionNodeSummary, actionCreationPeerSummary]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        return (stable, perTurn)
    }

    /// Returns the decay-weighted conversation history as proper API messages,
    /// filtering out intermediate/noise messages. Insert between the system message
    /// and the current user message in the request messages array.
    @KeepTalkingOperation
    private static func agentContextMessages(
        _ kt: KeepTalkingClientContext,
        _ context: KeepTalkingContext,
        excludingMessageID: UUID? = nil,
        excludingAgentTurnID: UUID? = nil
    ) async throws -> [AIMessage] {
        guard let contextID = context.id else {
            return []
        }

        let (_, _, selected) = try await loadContextSelection(
            contextID: contextID
        )(kt)

        return selected.flatMap(\.messages).compactMap { message -> AIMessage? in
            if let excludeID = excludingMessageID, message.id == excludeID {
                return nil
            }
            if let excludeTurnID = excludingAgentTurnID,
                message.agentTurnID == excludeTurnID
            {
                return nil
            }
            guard case .message = message.type else { return nil }
            switch message.sender {
                case .autonomous:
                    return .assistant(message.content)
                case .node(let nodeID):
                    let name = nodeID.friendlyNameToken
                    return .user("[\(name)] \(message.content)")
            }
        }
    }

    // MARK: - Thread segmentation helpers

    /// Groups all context messages into ordered (thread, [message]) pairs.
    /// Threads without any messages are omitted.
    private static func buildThreadedSegments(
        threads: [KeepTalkingThread],
        allMessages: [KeepTalkingContextMessage]
    ) -> [(thread: KeepTalkingThread, messages: [KeepTalkingContextMessage])] {
        guard !threads.isEmpty, !allMessages.isEmpty else { return [] }

        let sorted =
            threads
            .compactMap { thread -> (thread: KeepTalkingThread, range: ClosedRange<Int>)? in
                guard let range = thread.resolvedMessageRange(in: allMessages) else {
                    return nil
                }
                return (thread: thread, range: range)
            }
            .sorted { $0.range.lowerBound < $1.range.lowerBound }

        var result: [(thread: KeepTalkingThread, messages: [KeepTalkingContextMessage])] = []
        for (thread, range) in sorted {
            let slice = Array(allMessages[range])
            let chitterSet = Set(thread.chitterChatter)
            let filtered = slice.filter { msg in
                guard let id = msg.id else { return true }
                return !chitterSet.contains(id)
            }
            if !filtered.isEmpty {
                result.append((thread: thread, messages: filtered))
            }
        }
        return result
    }

    /// Applies exponential decay to select messages from each thread segment.
    ///
    /// - contextMain: takes up to `contextMainMessageBudget` tail messages with λ₀ decay.
    /// - stored/archived: all threads share `storedTotalMessageBudget` tail messages with λ₁ decay;
    ///   each individual thread receives a proportional slice.
    private static func decayWeightedSelection(
        segments: [(thread: KeepTalkingThread, messages: [KeepTalkingContextMessage])]
    ) -> [(thread: KeepTalkingThread?, messages: [KeepTalkingContextMessage])] {
        let λ₀ = Self.contextMainDecayLambda
        let λ₁ = Self.storedThreadDecayLambda

        /// Number of tail messages to keep for a thread with a given decay λ and budget cap.
        /// Uses `ceil(-ln(0.01) / λ)` — the position at which the weight drops below 1 %.
        func tailCount(lambda: Double, cap: Int, available: Int) -> Int {
            let depth = Int(ceil(-Foundation.log(0.01) / lambda))
            return min(cap, min(depth, available))
        }

        var result: [(thread: KeepTalkingThread?, messages: [KeepTalkingContextMessage])] = []

        let storedSegments = segments.filter { $0.thread.state != .contextMain }
        let mainSegments = segments.filter { $0.thread.state == .contextMain }

        // --- Completed threads: share storedTotalMessageBudget ---
        if !storedSegments.isEmpty {
            let perThread = max(1, Self.storedTotalMessageBudget / storedSegments.count)
            for seg in storedSegments {
                let n = tailCount(lambda: λ₁, cap: perThread, available: seg.messages.count)
                let selected = Array(seg.messages.suffix(n))
                result.append((thread: seg.thread, messages: selected))
            }
        }

        // --- Live thread (contextMain) ---
        for seg in mainSegments {
            let n = tailCount(lambda: λ₀, cap: Self.contextMainMessageBudget, available: seg.messages.count)
            let selected = Array(seg.messages.suffix(n))
            result.append((thread: seg.thread, messages: selected))
        }

        return result
    }

    // MARK: - Thread rendering helpers

    static func threadTopicName(
        for thread: KeepTalkingThread,
        messages: [KeepTalkingContextMessage],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        if let threadID = thread.id,
            let alias = aliasLookup.alias(for: .thread(threadID)),
            !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return alias
        }
        if let summary = thread.summary?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !summary.isEmpty
        {
            return summary
        }
        return derivedThreadTopic(from: messages)
    }

    private static func derivedThreadTopic(
        from messages: [KeepTalkingContextMessage]
    ) -> String {
        for message in messages.reversed() where message.type == .message {
            let normalized = normalizedTopicSnippet(message.content)
            if !normalized.isEmpty {
                return normalized
            }
        }
        return "untitled"
    }

    private static func normalizedTopicSnippet(_ raw: String) -> String {
        let collapsedWhitespace =
            raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsedWhitespace.isEmpty else {
            return ""
        }

        let withoutURLs = collapsedWhitespace.replacingOccurrences(
            of: #"https?://\S+"#,
            with: "",
            options: .regularExpression
        )
        let words =
            withoutURLs
            .split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else {
            return ""
        }
        return words.prefix(6).joined(separator: " ")
    }

    static func renderThreadMapSummary(
        segments: [(thread: KeepTalkingThread, messages: [KeepTalkingContextMessage])],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        guard !segments.isEmpty else { return "" }

        let labels = segments.map { seg -> String in
            let topic = threadTopicName(
                for: seg.thread,
                messages: seg.messages,
                aliasLookup: aliasLookup
            )
            if seg.thread.state == .contextMain {
                return "● \"\(topic)\""
            }
            let mark = seg.thread.state == .archived ? "⊘" : "✓"
            return "\(mark) \"\(topic)\""
        }.joined(separator: " → ")

        let currentLiveTopic =
            segments
            .last(where: { $0.thread.state == .contextMain })
            .map {
                threadTopicName(
                    for: $0.thread,
                    messages: $0.messages,
                    aliasLookup: aliasLookup
                )
            }

        if let currentLiveTopic {
            return """
                Conversation thread topics (oldest→newest, last live): \(labels)
                Current live thread topic: "\(currentLiveTopic)"
                """
        }

        return "Conversation thread topics (oldest→newest): \(labels)"
    }

    static func renderActionResources(
        _ resources: [KeepTalkingActionResourceContract]
    ) -> String {
        resources.map { resource in
            var entry = "\(resource.name) <\(resource.uri)>"
            var facts: [String] = []
            if let mime = resource.mimeType { facts.append(mime) }
            if let size = resource.size {
                facts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
            if !facts.isEmpty { entry += " (\(facts.joined(separator: ", ")))" }
            if let description = resource.description, !description.isEmpty {
                entry +=
                    " — "
                    + (description.count > 90
                        ? String(description.prefix(89)) + "…" : description)
            }
            return entry
        }.joined(separator: "; ")
    }

    static func renderActionNodeSummary(
        _ stubs: [KeepTalkingActionStub],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        guard !stubs.isEmpty else {
            return ""
        }

        let lines = stubs.map { stub in
            let nodeName = stub.ownerNodeID.friendlyNameToken
            let nodeTag = stub.isCurrentNode ? "\(nodeName) (current)" : nodeName
            let desc = stub.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let descSuffix = desc.isEmpty ? "" : "  description: \(desc)"
            let availabilitySuffix =
                stub.isAvailable
                ? ""
                : "  availability: unavailable"
                    + (stub.unavailableReason.map { " (\($0))" } ?? "")
            var line =
                "\(AIPromptPresets.actionCatalogEntryPrefix)\(stub.actionID.friendlyNameToken)  name: \(stub.name)  type: \(stub.kind.rawValue)  node: \(nodeTag)\(availabilitySuffix)\(descSuffix)"
            if !stub.objectContracts.isEmpty {
                line += "\n    objects: \(Self.renderObjectContracts(stub.objectContracts))"
            }
            if !stub.resources.isEmpty {
                line += "\n    resources: \(Self.renderActionResources(stub.resources))"
            }
            return line
        }

        return """
            \(AIPromptPresets.actionCatalogHeading) (use \(Self.runActionToolFunctionName) to execute, \(Self.ktSkillMetainfoToolFunctionName) to inspect skill manifests):
            Pass an action's `action:` word-name as `action_id` — copy it exactly. It is three words because words survive copying: a mistyped word is caught and corrected, whereas a mistyped hex digit silently becomes a valid-looking id for nothing.
            Types: mcp=external server tools · skill=directory-based agent skill · primitive=built-in operation · filesystem=sandboxed file access + context blob bridge · semanticretrieval=remote thread-memory search
            An `availability: unavailable` field marks an action that cannot run right now (the reason follows — e.g. its plugin is not connected): do not delegate to it; tell the user what it needs. It comes back on its own once that is fixed.
            A `resources:` line lists documents a plugin action declares (its guides and references, by uri): read one with \(Self.pluginResourcesToolFunctionName)(action_id, uri) before delegating when it would help frame the task.
            An `objects:` line lists an action's declared inputs/outputs (direction + whether it's a file) so you can plan data flow BETWEEN actions — feed one action's `out` to another's `in`. You never see or pass provider file paths; reference a produced file by the handle the action returns.
            A file `in` is REQUIRED and is never filled implicitly: an action does not see this conversation's attachments. You must pass that file's handle in `input_handles` on \(Self.runActionToolFunctionName) — get it from \(Self.contextAttachmentListingToolFunctionName) for a file already attached here, or from `kt_send_file` for a local file you hold. Calling such an action without a handle fails with "could not resolve its SOURCE".
            \(lines.joined(separator: "\n"))
            """
    }

    @KeepTalkingOperation
    private static func renderActionCreationPeerSummary(
        _ kt: KeepTalkingClientContext,
        _ entries: [KeepTalkingActionCreationCatalogEntry],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        let localNode = kt.config.node
        let currentNodeName = localNode.friendlyNameToken
        let currentAlias = aliasLookup.alias(for: .node(localNode))
        let currentAliasSuffix = currentAlias.map { "  (\($0))" } ?? ""
        var lines = ["- node: \(currentNodeName)\(currentAliasSuffix)  (current)"]

        for entry in entries {
            let name = entry.ownerNodeID.friendlyNameToken
            let alias = aliasLookup.alias(for: .node(entry.ownerNodeID))
            let aliasSuffix = alias.map { "  (\($0))" } ?? ""
            lines.append("- node: \(name)\(aliasSuffix)")
        }

        return """
            Action-creation nodes (pass a node's name as `node_id` on \(createActionToolFunctionName)):
            \(lines.joined(separator: "\n"))
            """
    }

    /// Renders declared object contracts PATH-FREE for the main agent: each shows
    /// name, file/value, direction (in/out/in·out), and description — never a path.
    static func renderObjectContracts(_ contracts: [KeepTalkingObjectContract]) -> String {
        contracts.map { contract in
            let direction: String
            switch contract.direction {
                case .input: direction = "in"
                case .output: direction = "out"
                case .inputOutput: direction = "in·out"
            }
            let kind = contract.isFile ? "file" : "value"
            let name = contract.name.isEmpty ? "(unnamed)" : contract.name
            let trimmed = contract.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = trimmed.isEmpty ? "" : " — \(trimmed)"
            return "\(name) (\(kind), \(direction))\(suffix)"
        }.joined(separator: "; ")
    }

    static func senderNodeIDs(_ messages: [KeepTalkingContextMessage]) -> Set<UUID> {
        Set(
            messages.compactMap { message -> UUID? in
                guard case .node(let nodeID) = message.sender else {
                    return nil
                }
                return nodeID
            }
        )
    }

    @KeepTalkingOperation
    private static func renderNodeNameSummary(
        _ kt: KeepTalkingClientContext,
        recentMessages: [KeepTalkingContextMessage],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        renderNodeNameSummary(
            nodeIDs: senderNodeIDs(recentMessages),
            aliasLookup: aliasLookup
        )(kt)
    }

    @KeepTalkingOperation
    private static func renderNodeNameSummary(
        _ kt: KeepTalkingClientContext,
        nodeIDs senderNodeIDs: Set<UUID>,
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        let localNode = kt.config.node
        var nodeIDs = senderNodeIDs
        nodeIDs.insert(localNode)

        let sortedNodeIDs = nodeIDs.sorted { $0.uuidString < $1.uuidString }
        let lines = sortedNodeIDs.map { nodeID in
            let prefix = nodeID == localNode ? "current_node" : "node"
            let alias = aliasLookup.alias(for: .node(nodeID))
            let aliasSuffix = alias.map { "  (\($0))" } ?? ""
            return "- \(prefix): \(nodeID.friendlyNameToken)\(aliasSuffix)"
        }

        return """
            Known nodes in this context. Each is listed by its stable name, with the user's own label in parentheses where they set one:
            Refer to a node by the name, never the parenthesised label — the label is decoration and cannot be resolved. Raw ids are not needed and are not shown.
            \(lines.joined(separator: "\n"))
            """
    }

    @KeepTalkingOperation(.public)
    private static func voiceRoutingContext(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        sessionID: UUID?
    ) async -> String {
        let db = kt.localStore.database
        var sections: [String] = []

        sections.append("Environment:\n\(KeepTalkingEnvironmentContext.summaryLine())")

        let activeSideNotes =
            (try? await KeepTalkingSideNote.query(on: db)
                .filter(\.$context.$id, .equal, contextID)
                .filter(\.$isArchived == false)
                .sort(\.$updatedAt, .descending)
                .all()
                .map(KeepTalkingSideNoteDTO.init)) ?? []
        if !activeSideNotes.isEmpty {
            let body = activeSideNotes.map { "[\($0.key)] \($0.value ?? "")" }.joined(separator: "\n")
            sections.append(
                """
                Side notes:
                Active notes track plans, open questions, and state that must survive \
                across turns. They may also contain conventions, standard operating \
                procedures, and instructions you must follow. Archived notes no longer \
                appear here. To create, update, or archive a note, delegate the request \
                to the backend agent.
                \(body)
                """
            )
        }

        let nameLookup = (try? await KeepTalkingNodesActuator.aliasLookup()(db))?.scoped(to: contextID)
        if let aliasLookup = nameLookup,
            let (allMessages, threadedSegments, _) = try? await loadContextSelection(
                contextID: contextID
            )(kt)
        {
            let threadMap = renderThreadMapSummary(
                segments: threadedSegments,
                aliasLookup: aliasLookup
            )
            if !threadMap.isEmpty { sections.append(threadMap) }

            let nodeNames = renderNodeNameSummary(
                recentMessages: allMessages,
                aliasLookup: aliasLookup
            )(kt)
            if !nodeNames.isEmpty { sections.append(nodeNames) }

            let tail = voiceRoutingTail(messages: allMessages, aliasLookup: aliasLookup)
            if !tail.isEmpty { sections.append(tail) }
        }

        if let sessionID,
            let lines = try? await KeepTalkingVoiceActuator.loadVoiceTranscriptLines(
                forSession: sessionID
            )(db),
            !lines.isEmpty
        {
            let recent = lines.suffix(20)
            var block = "Ongoing voice call transcript (most recent lines):"
            var remaining = 400
            for line in recent {
                let speaker = line.author.friendlyNameToken
                let entry = "\n[\(speaker)]: \(line.text)"
                guard remaining > 0 else { break }
                let clipped = String(entry.prefix(remaining))
                block += clipped
                remaining -= clipped.count
            }
            sections.append(block)
        }

        return sections.joined(separator: "\n\n")
    }

    private static func voiceRoutingTail(
        messages: [KeepTalkingContextMessage],
        aliasLookup: KeepTalkingAliasLookup
    ) -> String {
        let turns = messages.filter { $0.type == .message }.suffix(8)
        guard !turns.isEmpty else { return "" }

        let perMessageCap = 600
        var block =
            "Recent conversation (use this to understand what's going on and to answer directly when you can):"
        for message in turns {
            let speaker: String
            switch message.sender {
                case .autonomous:
                    speaker = "assistant"
                case .node(let nodeID):
                    speaker = nodeID.friendlyNameToken
            }
            let content =
                message.content.count > perMessageCap
                ? String(message.content.prefix(perMessageCap)) + "…"
                : message.content
            block += "\n[\(speaker)]: \(content)"
        }
        return block
    }

    // MARK: - Shared utilities

    static func previewList(_ values: [String], maxItems: Int) -> String {
        guard !values.isEmpty else {
            return "<none>"
        }
        if values.count <= maxItems {
            return values.joined(separator: ", ")
        }
        let preview = values.prefix(maxItems).joined(separator: ", ")
        return "\(preview), ...[\(values.count - maxItems) more]"
    }

    static func clipped(_ text: String, maxCharacters: Int) -> String {
        skillCatalogContextLoader.clipped(text, maxCharacters: maxCharacters)
    }

    static func jsonString(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object) else {
            return "{\"ok\":false,\"error\":\"invalid_json_object\"}"
        }
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys]
            ),
            let text = String(data: data, encoding: .utf8)
        else {
            return "{\"ok\":false,\"error\":\"json_encoding_failed\"}"
        }
        return text
    }

}
