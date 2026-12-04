import Crypto
import FluentKit
import Foundation

// MARK: - In and out

/// What one turn hands the transcript build: the message, the models the
/// consultants borrow, and what the system prompt is rendered from.
struct OrchestrationTurn: Sendable {
    let agent: KeepTalkingAgentConfiguration
    let prompt: String
    let userMessage: AIMessage
    let promptMessageID: UUID?
    let agentTurnID: UUID
    let resumingCheckpoint: Bool
    let tools: [KeepTalkingActionToolDefinition]
    let turnConfiguration: AITurnConfiguration
    let actionStubs: [KeepTalkingActionStub]
    let remoteActionCreationActions: [KeepTalkingActionCreationCatalogEntry]
    let aliasLookup: KeepTalkingAliasLookup
    let hasCurrentPromptAttachments: Bool
    let allowAutomaticToolUse: Bool
    let currentDate: String
    let platform: String
    let workspaces: [KeepTalkingWorkspaceSection]

    var excludedAgentTurnID: UUID? { resumingCheckpoint ? agentTurnID : nil }
}

/// The request the main loop starts from.
struct OrchestrationTranscript: Sendable {
    let messages: [AIMessage]
    let turnConfiguration: AITurnConfiguration
    let role: AITurnTelemetry.Role
    let search: ThreadSearchHandOver
}

// MARK: - The build

extension KeepTalkingOrchestrationActuator {
    static func withOrchestrationTranscript<Result>(
        _ kt: KeepTalkingClientContext,
        _ context: KeepTalkingContext,
        providerProfile: AIModelProfile?,
        alternativeStrategy: KeepTalkingOrchestrationStrategy? = nil,
        turn: OrchestrationTurn,
        _ body: (OrchestrationTranscript) async throws -> Result
    ) async throws -> Result {
        let strategy = alternativeStrategy ?? .legacy
        let ledger = try await orchestrationLedger(
            contextID: try context.requireID(),
            layout: strategy.layout,
            revealedThreadsKept: strategy.revealedThreadsKept,
            revealedCeilingTokens: strategy.presentedTokens(for: providerProfile),
            aliasLookup: turn.aliasLookup,
            excludingAgentTurnID: turn.excludedAgentTurnID
        )(kt)
        let plan = OrchestrationPlan(ledger, strategy: strategy, profile: providerProfile)
        let consultant = ThreadConsultant(
            strategy: strategy,
            profile: providerProfile,
            main: turn.agent.main,
            contextID: ledger.contextID,
            agentTurnID: turn.agentTurnID
        )
        async let threadConsults = fanOut(plan, consultant: consultant, turn: turn)(kt)
        async let workspaceConsults = consultWorkspaces(
            turn.workspaces,
            strategy: strategy,
            brief: workspaceBrief(plan, turn: turn)(kt),
            with: consultant
        )(kt)
        let resolution = await threadConsults
        let workspaces = await workspaceConsults
        let search = ThreadSearchHandOver(
            strategy: strategy,
            profile: providerProfile,
            consultant: consultant,
            userPrompt: turn.prompt
        )
        let transcript = try await stitch(
            plan,
            resolution,
            workspaces: workspaces,
            search: search,
            context: context,
            turn: turn
        )(kt)

        return try await body(transcript)
    }

    static func promptCacheKey(for contextID: UUID) -> String {
        let digest = SHA256.hash(
            data: Data("keeptalking.context.\(contextID.uuidString.lowercased())".utf8)
        )
        return "kt-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 1. First pass

/// Everything the context holds that a transcript is built from, read once
/// per run (§3.1): a peer's sync or a moved turning point mid-run changes the
/// store, not this.
struct OrchestrationLedger: Sendable {
    let contextID: UUID
    let threads: [OrchestratedThread]
    let sideNotes: [KeepTalkingSideNoteDTO]
    let revealed: [RetrievedThread]

    var live: OrchestratedThread? { threads.last { $0.state == .contextMain } }
}

extension KeepTalkingOrchestrationActuator {
    static let revealScanRows = 512

    @KeepTalkingOperation
    private static func orchestrationLedger(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        layout: KeepTalkingOrchestrationStrategy.Layout,
        revealedThreadsKept: Int,
        revealedCeilingTokens: Int,
        aliasLookup: KeepTalkingAliasLookup,
        excludingAgentTurnID: UUID?
    ) async throws -> OrchestrationLedger {
        let database = kt.localStore.database
        let messages: [KeepTalkingContextMessage]
        let threads: [OrchestratedThread]
        switch layout {
            case .orchestrated:
                messages = try await KeepTalkingContextMessage.query(on: database)
                    .filter(\.$context.$id, .equal, contextID)
                    .all()
                    .sortedForSync()
                threads = try await orchestratedThreads(
                    kt,
                    messages,
                    contextID: contextID,
                    aliasLookup: aliasLookup
                )
            case .legacy:
                messages = try await KeepTalkingMessagingActuator.messagePage(
                    in: contextID,
                    direction: .backward,
                    limit: revealScanRows,
                    attachments: .none
                )(database).messages
                threads = []
        }

        var revealed: [RetrievedThread] = []
        for threadID in await revealedThreadIDs(
            in: messages,
            excludingAgentTurnID: excludingAgentTurnID,
            limit: revealedThreadsKept
        )(kt) {
            if let thread = try? await retrievedThread(
                threadID,
                score: 0,
                aliasLookup: aliasLookup,
                ceilingTokens: revealedCeilingTokens
            )(kt) {
                revealed.append(thread)
            }
        }

        let sideNotes =
            try await KeepTalkingSideNote.query(on: database)
            .filter(\.$context.$id == contextID)
            .filter(\.$isArchived == false)
            .all()
            .map(KeepTalkingSideNoteDTO.init)
            .sorted { $0.key < $1.key }

        return OrchestrationLedger(
            contextID: contextID,
            threads: threads,
            sideNotes: sideNotes,
            revealed: revealed
        )
    }

    private static func orchestratedThreads(
        _ kt: KeepTalkingClientContext,
        _ allMessages: [KeepTalkingContextMessage],
        contextID: UUID,
        aliasLookup: KeepTalkingAliasLookup
    ) async throws -> [OrchestratedThread] {
        let threadRows = try await KeepTalkingThread.query(on: kt.localStore.database)
            .filter(\.$context.$id, .equal, contextID)
            .all()

        func rows(_ slice: ArraySlice<KeepTalkingContextMessage>, chitter: Set<UUID>)
            -> [OrchestratedRow]
        {
            slice.compactMap { message in
                guard let id = message.id, case .message = message.type else { return nil }
                return OrchestratedRow(
                    id: id,
                    timestamp: message.timestamp,
                    sender: message.sender,
                    content: message.content,
                    agentTurnID: message.agentTurnID,
                    isChitterChatter: chitter.contains(id)
                )
            }
        }

        var threads: [OrchestratedThread] =
            threadRows
            .compactMap { thread -> (KeepTalkingThread, ClosedRange<Int>)? in
                guard let range = thread.resolvedMessageRange(in: allMessages) else { return nil }
                return (thread, range)
            }
            .sorted { $0.1.lowerBound < $1.1.lowerBound }
            .compactMap { thread, range in
                guard let threadID = thread.id else { return nil }
                return OrchestratedThread(
                    threadID: threadID,
                    state: thread.state,
                    startMessageID: thread.$startMessage.id ?? allMessages[range.lowerBound].id,
                    name: threadTopicName(
                        for: thread,
                        messages: Array(allMessages[range]),
                        aliasLookup: aliasLookup
                    ),
                    rows: rows(allMessages[range], chitter: Set(thread.chitterChatter))
                )
            }
        if threads.isEmpty || !threads.contains(where: { $0.state == .contextMain }) {
            let lastStoredEnd =
                threadRows
                .compactMap { $0.resolvedMessageRange(in: allMessages)?.upperBound }
                .max()
            let liveStart = lastStoredEnd.map { $0 + 1 } ?? 0
            if liveStart < allMessages.count {
                threads.append(
                    OrchestratedThread(
                        threadID: contextID,
                        state: .contextMain,
                        startMessageID: allMessages[liveStart].id,
                        name: "untitled",
                        rows: rows(allMessages[liveStart...], chitter: [])
                    )
                )
            }
        }
        return threads
    }
}

// MARK: - 2. Chunking

/// The ledger cut by the strategy for this model. Pure: no model calls, no
/// writes.
struct OrchestrationPlan: Sendable {
    let strategy: KeepTalkingOrchestrationStrategy
    let profile: AIModelProfile?
    let ledger: OrchestrationLedger
    let consultChunks: [ConsultChunk]
    let index: [OrchestratedThread]
    let revealed: [RetrievedThread]

    init(_ ledger: OrchestrationLedger, strategy: KeepTalkingOrchestrationStrategy, profile: AIModelProfile?) {
        self.strategy = strategy
        self.profile = profile
        self.ledger = ledger

        let chunks = KeepTalkingOrchestrationActuator.consultChunks(
            storedIn: ledger.threads, targetTokens: strategy.chunkTokens(for: profile))
        let window =
            strategy.layout == .orchestrated && strategy.consultsStoredThreads
            ? Array(chunks.suffix(max(0, strategy.consultWindowChunks))) : []
        consultChunks = window
        let consulted = Set(window.flatMap { $0.parts.map(\.thread.threadID) })
        index =
            strategy.layout == .orchestrated
            ? ledger.threads.filter { $0.state != .contextMain && !consulted.contains($0.threadID) } : []

        var revealedLeft = strategy.presentedTokens(for: profile)
        var revealed: [RetrievedThread] = []
        for thread in ledger.revealed where thread.thread.threadID != ledger.live?.threadID {
            guard thread.tokens <= revealedLeft else { continue }
            revealedLeft -= thread.tokens
            revealed.append(thread)
        }
        self.revealed = revealed
    }
}

// MARK: - 3. Fan-out

extension KeepTalkingOrchestrationActuator {
    @KeepTalkingOperation
    private static func fanOut(
        _ kt: KeepTalkingClientContext,
        _ plan: OrchestrationPlan,
        consultant: ThreadConsultant,
        turn: OrchestrationTurn
    ) async -> ThreadConsultResolution? {
        guard !plan.consultChunks.isEmpty else { return nil }

        let strategy = plan.strategy

        return await consult(
            plan.consultChunks,
            brief: .turn(
                userMessage: speakerTagged(turn.userMessage, node: kt.config.node),
                liveTail: (plan.ledger.live?.rows ?? [])
                    .filter { $0.id != turn.promptMessageID }
                    .suffix(strategy.consultLiveTailRows)
                    .map(\.message)
            ),
            with: consultant,
            presentedLastTurn: strategy.claimsMarkTurningPoints
                ? kt.contextOrchestrationMemory[plan.ledger.contextID]?.presentedThreadStarts
                    ?? [] : []
        )(kt)
    }

    @KeepTalkingOperation
    private static func workspaceBrief(
        _ kt: KeepTalkingClientContext,
        _ plan: OrchestrationPlan,
        turn: OrchestrationTurn
    ) -> ThreadConsultBrief {
        let node = kt.config.node
        return .workspace(
            userMessage: speakerTagged(turn.userMessage, node: node),
            liveTail: (plan.ledger.live?.rows ?? [])
                .filter { $0.id != turn.promptMessageID }
                .suffix(plan.strategy.consultLiveTailRows)
                .map(\.message)
        )
    }
}

// MARK: - 4. Stitching

extension KeepTalkingOrchestrationActuator {
    @KeepTalkingOperation
    private static func stitch(
        _ kt: KeepTalkingClientContext,
        _ plan: OrchestrationPlan,
        _ resolution: ThreadConsultResolution?,
        workspaces: [WorkspaceConsultFinding],
        search: ThreadSearchHandOver,
        context: KeepTalkingContext,
        turn: OrchestrationTurn
    ) async throws -> OrchestrationTranscript {
        switch plan.strategy.layout {
            case .legacy:
                return try await stitchLegacy(
                    kt,
                    plan,
                    search: search,
                    context: context,
                    turn: turn
                )
            case .orchestrated:
                return try await stitchOrchestrated(
                    kt,
                    plan,
                    resolution,
                    workspaces: workspaces,
                    search: search,
                    context: context,
                    turn: turn
                )
        }
    }

    static func revealedSection(_ threads: [RetrievedThread]) -> String? {
        guard !threads.isEmpty else { return nil }
        return "Threads your earlier searches revealed (verbatim, oldest first):\n"
            + verbatimTranscript(threads)
    }

    private static func stitchLegacy(
        _ kt: KeepTalkingClientContext,
        _ plan: OrchestrationPlan,
        search: ThreadSearchHandOver,
        context: KeepTalkingContext,
        turn: OrchestrationTurn
    ) async throws -> OrchestrationTranscript {
        let contextTranscript = try await agentContextTranscript(
            context,
            actionStubs: turn.actionStubs,
            remoteActionCreationEntries: turn.remoteActionCreationActions
        )(kt)
        var contextMessages = try await agentContextMessages(
            context,
            excludingMessageID: turn.promptMessageID,
            excludingAgentTurnID: turn.excludedAgentTurnID
        )(kt)
        let systemPrompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: promptToolNames,
                currentPromptIncludesAttachments: turn.hasCurrentPromptAttachments,
                currentPromptShouldAvoidAutomaticToolUse: turn.hasCurrentPromptAttachments
                    && !turn.allowAutomaticToolUse,
                sideNotes: plan.ledger.sideNotes,
                workspaces: turn.workspaces,
                contextTranscript: contextTranscript,
                currentDate: turn.currentDate,
                platform: turn.platform,
                responseLanguages: turn.agent.responseLanguages,
                modelProfile: plan.profile
            )
        )
        let revealed = revealedSection(plan.revealed).map { AIMessage.system($0) }
        if let inputBudget = plan.profile?.inputTokenBudget {
            let fixedCost =
                AIMessage.system(systemPrompt).approximateTokenCount
                + turn.userMessage.approximateTokenCount
                + (revealed?.approximateTokenCount ?? 0)
            let historyBudget = max(0, inputBudget - fixedCost - inputBudget / 5)
            let trimmed = contextMessages.trimmedToTokenBudget(historyBudget)
            if trimmed.droppedCount > 0 {
                kt.onLog?(
                    "[ai] trimmed \(trimmed.droppedCount) of \(contextMessages.count) history message(s) to fit \(inputBudget)-token input budget"
                )
            }
            contextMessages = trimmed.messages
        }
        return OrchestrationTranscript(
            messages: [AIMessage.system(systemPrompt)] + (revealed.map { [$0] } ?? [])
                + contextMessages + [turn.userMessage],
            turnConfiguration: turn.turnConfiguration,
            role: .main,
            search: search
        )
    }

    private static func stitchOrchestrated(
        _ kt: KeepTalkingClientContext,
        _ plan: OrchestrationPlan,
        _ resolution: ThreadConsultResolution?,
        workspaces: [WorkspaceConsultFinding],
        search: ThreadSearchHandOver,
        context: KeepTalkingContext,
        turn: OrchestrationTurn
    ) async throws -> OrchestrationTranscript {
        let strategy = plan.strategy
        let ledger = plan.ledger
        let contextID = ledger.contextID
        let memory = kt.contextOrchestrationMemory[contextID]
        var turnConfiguration = turn.turnConfiguration
        turnConfiguration.promptCacheKey = promptCacheKey(for: contextID)
        turnConfiguration.toolsCacheBoundary = .durable

        var claimMarked = false
        if strategy.claimsMarkTurningPoints, let answering = resolution?.answering,
            let promptMessageID = turn.promptMessageID
        {
            claimMarked =
                (try? await KeepTalkingMessagingActuator.markTurningPoint(
                    at: promptMessageID,
                    previousTopicName: ledger.live?.name,
                    currentTopicName: answering.thread.name,
                    in: contextID
                )(kt.context)) ?? false
        }

        let nodeIDs = Set(
            ledger.threads.flatMap(\.rows).compactMap { row -> UUID? in
                if case .node(let nodeID) = row.sender { return nodeID }
                return nil
            }
        )
        let parts = try await agentContextTranscriptParts(
            context,
            actionStubs: turn.actionStubs,
            remoteActionCreationEntries: turn.remoteActionCreationActions,
            threadMap: orchestratedThreadMap(ledger.threads),
            nodeIDs: nodeIDs
        )(kt)
        let systemPrompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: promptToolNames,
                contextTranscript: parts.stable,
                currentDate: turn.currentDate,
                platform: turn.platform,
                responseLanguages: turn.agent.responseLanguages,
                modelProfile: plan.profile,
                layout: .orchestrated
            )
        )
        let currentPromptGuidance =
            turn.hasCurrentPromptAttachments
            ? OrchestrationPromptFactor.currentPromptAttachments(
                attachmentListing: promptToolNames[.attachmentListing],
                attachmentReader: promptToolNames[.attachmentReader],
                avoidAutomaticToolUse: !turn.allowAutomaticToolUse
            ).rendered
            : ""
        let turnContext = OrchestratedPrompt.TurnContextParts(
            currentDate: turn.currentDate,
            currentPromptGuidance: currentPromptGuidance,
            sideNotes: ledger.sideNotes,
            perTurnTranscript: parts.perTurn
        )
        let userMessage = speakerTagged(turn.userMessage, node: kt.config.node)
        var excluded: Set<UUID> = turn.promptMessageID.map { [$0] } ?? []
        func render() -> OrchestratedPrompt {
            renderOrchestratedPrompt(
                systemPrompt: systemPrompt,
                index: plan.index,
                live: ledger.live,
                userMessage: userMessage,
                turnContext: turnContext,
                excludingRowIDs: excluded,
                excludingAgentTurnID: turn.excludedAgentTurnID
            )
        }
        var rendered = render()
        if let inputBudget = plan.profile?.inputTokenBudget {
            let limit = inputBudget - strategy.outputReserveTokens
            let liveIDs = ledger.live?.rows.map(\.id) ?? []
            var dropped = 0
            while rendered.prefixTokens > limit, dropped < liveIDs.count {
                dropped = min(liveIDs.count, dropped + 32)
                excluded.formUnion(liveIDs.prefix(dropped))
                rendered = render()
            }
            if dropped > 0 {
                kt.onLog?(
                    "[orchestration] live thread over the \(inputBudget)-token input budget: dropped its oldest \(dropped) row(s)"
                )
            }
        }

        var sections: [String] = workspaces.map {
            workspaceSection(
                $0,
                snapshotTool: promptToolNames[.workspaceSnapshot],
                mutateTool: promptToolNames[.workspaceMutate]
            )
        }
        let consultedWorkspaces = workspaces.filter(\.consulted)
        if !consultedWorkspaces.isEmpty {
            kt.onLog?(
                "[orchestration] workspace consults "
                    + consultedWorkspaces.map {
                        "\"\($0.section.manifest.title)\"="
                            + ($0.failure.map { "failed: \($0)" }
                                ?? "\($0.relevant ? $0.facts.count : 0)f")
                    }.joined(separator: ", ")
            )
        }
        var transcripts: PresentedTranscripts?
        if let resolution {
            let cited = resolution.citedEntries
            if !cited.isEmpty {
                let window = plan.profile?.inputTokenBudget ?? 128_000
                let budget =
                    window - rendered.prefixTokens - turnContext.row().approximateTokenCount
                    - strategy.outputReserveTokens
                transcripts = PresentedTranscripts.window(
                    cited,
                    budget: budget,
                    cap: strategy.presentedTokens(for: plan.profile)
                )
            }
            sections += collectorSections(
                resolution: resolution,
                transcripts: transcripts,
                claimMarked: claimMarked
            )
        }
        if let revealed = revealedSection(plan.revealed) { sections.append(revealed) }
        if !sections.isEmpty {
            rendered.messages[rendered.trailingRowIndex] = turnContext.row(extraSections: sections)
        }

        let liveExtends =
            memory.map { Array(rendered.liveRowIDs.prefix($0.liveRowIDs.count)) == $0.liveRowIDs }
            ?? false
        let prefixDirty =
            memory?.durablePrefixDigest != rendered.durablePrefixDigest || !liveExtends
        kt.onLog?(
            "[orchestration] live=\"\(ledger.live?.name ?? "-")\" (\(rendered.liveRowIDs.count) rows) consulted=\(Set(plan.consultChunks.flatMap { $0.parts.map(\.threadLabel) }).count) index=\(plan.index.count) prefix≈\(rendered.prefixTokens) tok dirty=\(prefixDirty) revealed=\(plan.revealed.count)"
        )
        if let resolution {
            let failures = resolution.failures
            kt.onLog?(
                "[orchestration] consults \(plan.consultChunks.count) chunk(s) (\(plan.consultChunks.map { "\($0.threadCount)t/\($0.tokens)tok" }.joined(separator: ", "))) → \(resolution.findings.count) relevant thread(s): \(resolution.findings.map { "\"\($0.thread.name)\"=\($0.verdict.rawValue) \($0.facts.count)f/\($0.citedRows.count)r" }.joined(separator: ", "))"
                    + (resolution.answering.map {
                        " resumes=\"\($0.thread.name)\"\(claimMarked ? " (marked)" : "")"
                    } ?? "")
                    + (transcripts.map {
                        " cited≈\($0.tokens) tok\($0.truncationNote == nil ? "" : " (truncated)")"
                    } ?? "")
                    + (failures.isEmpty ? "" : " failures=[\(failures.joined(separator: "; "))]")
            )
        }
        kt.contextOrchestrationMemory.update(contextID) { memory in
            memory.durablePrefixDigest = rendered.durablePrefixDigest
            memory.liveRowIDs = rendered.liveRowIDs
            if let resolution {
                memory.presentedThreadStarts = Set(
                    resolution.findings.filter { $0.verdict == .present }.compactMap(
                        \.thread.startMessageID
                    )
                )
            }
        }
        return OrchestrationTranscript(
            messages: rendered.messages,
            turnConfiguration: turnConfiguration,
            role: plan.consultChunks.isEmpty && consultedWorkspaces.isEmpty ? .main : .collector,
            search: search
        )
    }

    static func speakerTagged(_ message: AIMessage, node: UUID) -> AIMessage {
        let tag = "[\(node.friendlyNameToken)] "
        switch message.content {
            case .text(let text):
                return AIMessage(role: message.role, content: .text(tag + text), name: message.name)
            case .parts(var parts):
                if let first = parts.firstIndex(where: { if case .text = $0 { return true } else { return false } }),
                    case .text(let text) = parts[first]
                {
                    parts[first] = .text(tag + text)
                } else {
                    parts.insert(.text(tag.trimmingCharacters(in: .whitespaces)), at: 0)
                }
                return AIMessage(role: message.role, content: .parts(parts), name: message.name)
            case nil:
                return message
        }
    }
}
