import FluentKit
import Foundation

extension KeepTalkingVoiceActuator {
    private static let sealProbeWaitSeconds: TimeInterval = 3

    // MARK: - Call record (in-memory)

    @discardableResult
    @KeepTalkingOperation
    private static func ensureVoiceCall(
        _ kt: KeepTalkingClientContext,
        sessionID: UUID,
        contextID: UUID,
        participant: UUID? = nil,
        startedAt: Date = Date()
    ) -> KeepTalkingVoiceCallRecord? {
        let result = kt.voiceCalls.ensure(
            id: sessionID,
            contextID: contextID,
            participant: participant,
            startedAt: startedAt
        )
        if result.created {
            kt.onLog?(
                "[voice-transcript] new call record=\(sessionID.uuidString.prefix(8)) context=\(contextID.uuidString.prefix(8)) participant=\(participant?.uuidString.prefix(8) ?? "—")"
            )
        } else if result.addedParticipant, let participant {
            kt.onLog?(
                "[voice-transcript] call=\(sessionID.uuidString.prefix(8)) +participant=\(participant.uuidString.prefix(8)) (\(result.record.participants.count) total)"
            )
        }

        return result.record
    }

    // MARK: - Local append (publish)

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func appendVoiceTranscriptLine(
        _ kt: KeepTalkingClientContext,
        sessionID: UUID,
        contextID: UUID,
        text: String,
        source: KeepTalkingVoiceTranscriptSource,
        lineID: UUID? = nil
    ) async throws -> UUID {
        let db = kt.localStore.database
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            kt.onLog?(
                "[voice-transcript] skip empty local line session=\(sessionID.uuidString.prefix(8))"
            )

            return lineID ?? UUID()
        }
        let author = kt.config.node
        let sender: KeepTalkingContextMessage.Sender
        switch source {
            case .local:
                sender = .node(node: author)
            case .realtime:
                let trimmedName = kt.localVoiceAgentName?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let agentName = trimmedName.flatMap { $0.isEmpty ? nil : $0 } ?? "ai"
                sender = .autonomous(name: agentName, node: author, model: nil)
        }
        ensureVoiceCall(
            sessionID: sessionID,
            contextID: contextID,
            participant: author
        )(kt)

        if let lineID,
            let existing = try await KeepTalkingVoiceTranscriptLine.find(lineID, on: db)
        {
            guard existing.text != trimmed else { return lineID }
            existing.text = trimmed
            existing.sender = sender
            try await existing.update(on: db)
            let payload = KeepTalkingVoiceCallTranscriptLinePayload(
                from: author,
                contextID: contextID,
                sessionID: sessionID,
                lineID: lineID,
                sequence: existing.sequence,
                text: trimmed,
                sender: sender,
                timestampMs: UInt64(existing.timestamp.timeIntervalSince1970 * 1000)
            )
            try? KeepTalkingTransferActuator.sendEnvelope(payload)(kt)
            kt.onLog?(
                "[voice-transcript] ~revise line=\(lineID.uuidString.prefix(8)) seq=\(existing.sequence) chars=\(trimmed.count)"
            )
            kt.signals.voiceTranscriptLines.send(payload)

            return lineID
        }

        let sequence = try await nextSequence(db, sessionID: sessionID, author: author)
        let now = Date()
        let newID = lineID ?? UUID()

        let line = KeepTalkingVoiceTranscriptLine(
            id: newID,
            sessionID: sessionID,
            contextID: contextID,
            author: author,
            text: trimmed,
            sender: sender,
            timestamp: now,
            sequence: sequence
        )
        try await line.create(on: db)
        kt.onLog?(
            "[voice-transcript] +local line session=\(sessionID.uuidString.prefix(8)) seq=\(sequence) src=\(source.rawValue) chars=\(trimmed.count): \"\(trimmed.prefix(60))\""
        )

        let payload = KeepTalkingVoiceCallTranscriptLinePayload(
            from: author,
            contextID: contextID,
            sessionID: sessionID,
            lineID: newID,
            sequence: sequence,
            text: trimmed,
            sender: sender,
            timestampMs: UInt64(now.timeIntervalSince1970 * 1000)
        )

        do {
            try KeepTalkingTransferActuator.sendEnvelope(payload)(kt)
            kt.onLog?(
                "[voice-transcript] → broadcast line=\(newID.uuidString.prefix(8)) seq=\(sequence)"
            )
        } catch {
            kt.onLog?(
                "[voice-transcript] broadcast FAILED (line persisted, will backfill): \(error.localizedDescription)"
            )
        }

        kt.signals.voiceTranscriptLines.send(payload)

        return newID
    }

    // MARK: - Incoming (receive)

    @discardableResult
    @KeepTalkingOperation
    private static func handleIncomingVoiceTranscriptLine(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingVoiceCallTranscriptLinePayload
    ) async throws -> Bool {
        let db = kt.localStore.database
        if payload.from == kt.config.node {
            return false
        }
        if let existing = try await KeepTalkingVoiceTranscriptLine.find(payload.lineID, on: db) {
            guard existing.text != payload.text else {
                kt.onLog?(
                    "[voice-transcript] dup incoming line=\(payload.lineID.uuidString.prefix(8)) — unchanged"
                )

                return false
            }
            existing.text = payload.text
            existing.sender = payload.sender
            try await existing.update(on: db)
            kt.onLog?(
                "[voice-transcript] ←~ revise line=\(payload.lineID.uuidString.prefix(8)) from=\(payload.from.uuidString.prefix(8)): \"\(payload.text.prefix(60))\""
            )
            kt.signals.voiceTranscriptLines.send(payload)

            return true
        }
        ensureVoiceCall(
            sessionID: payload.sessionID,
            contextID: payload.contextID,
            participant: payload.from
        )(kt)
        let line = KeepTalkingVoiceTranscriptLine(
            id: payload.lineID,
            sessionID: payload.sessionID,
            contextID: payload.contextID,
            author: payload.from,
            text: payload.text,
            sender: payload.sender,
            timestamp: Date(timeIntervalSince1970: Double(payload.timestampMs) / 1000),
            sequence: payload.sequence
        )
        do {
            try await line.create(on: db)
        } catch {
            let exists =
                try await KeepTalkingVoiceTranscriptLine.query(on: db)
                .filter(\.$id == payload.lineID)
                .count() > 0
            guard exists else { throw error }
            kt.onLog?(
                "[voice-transcript] dup incoming line=\(payload.lineID.uuidString.prefix(8)) — concurrent delivery"
            )

            return false
        }
        kt.onLog?(
            "[voice-transcript] ← line session=\(payload.sessionID.uuidString.prefix(8)) from=\(payload.from.uuidString.prefix(8)) seq=\(payload.sequence): \"\(payload.text.prefix(60))\""
        )
        kt.signals.voiceTranscriptLines.send(payload)

        return true
    }

    // MARK: - Query

    @KeepTalkingOperation(.public)
    private static func loadVoiceTranscriptLines(
        _ database: any Database,
        forSession sessionID: UUID
    ) async throws -> [KeepTalkingVoiceTranscriptLine] {
        return try await KeepTalkingVoiceTranscriptLine.query(on: database)
            .filter(\.$sessionID == sessionID)
            .sort(\.$timestamp, .ascending)
            .sort(\.$sequence, .ascending)
            .all()
    }

    @KeepTalkingOperation(.public)
    private static func voiceTranscriptSessionSummaries(
        _ database: any Database,
        in contextID: UUID
    ) async throws -> [KeepTalkingVoiceTranscriptSessionSummary] {
        let lines = try await KeepTalkingVoiceTranscriptLine.query(on: database)
            .filter(\.$contextID == contextID)
            .sort(\.$timestamp, .ascending)
            .sort(\.$sequence, .ascending)
            .all()
        guard !lines.isEmpty else { return [] }

        var order: [UUID] = []
        var grouped: [UUID: [KeepTalkingVoiceTranscriptLine]] = [:]
        for line in lines {
            if grouped[line.sessionID] == nil { order.append(line.sessionID) }
            grouped[line.sessionID, default: []].append(line)
        }

        return
            order
            .compactMap { sessionID -> KeepTalkingVoiceTranscriptSessionSummary? in
                guard let group = grouped[sessionID],
                    let first = group.first,
                    let last = group.last
                else { return nil }
                var authorOrder: [UUID] = []
                var seenAuthors = Set<UUID>()
                var byteCount = 0
                for line in group {
                    if seenAuthors.insert(line.author).inserted {
                        authorOrder.append(line.author)
                    }
                    byteCount += line.text.utf8.count
                }
                return KeepTalkingVoiceTranscriptSessionSummary(
                    sessionID: sessionID,
                    contextID: contextID,
                    lineCount: group.count,
                    firstAt: first.timestamp,
                    lastAt: last.timestamp,
                    authors: authorOrder,
                    textByteCount: byteCount
                )
            }
            .sorted { $0.lastAt > $1.lastAt }
    }

    @KeepTalkingOperation
    private static func renderVoiceTranscript(
        _ database: any Database,
        forSession sessionID: UUID,
        in contextID: UUID,
        aliasLookup: KeepTalkingAliasLookup,
        maxCharacters: Int? = nil
    ) async throws -> String? {
        let lines = try await loadVoiceTranscriptLines(forSession: sessionID)(database)
            .filter { $0.contextID == contextID }
        guard !lines.isEmpty else { return nil }

        let time = DateFormatter()
        time.dateFormat = "HH:mm"
        let participantCount = Set(lines.map(\.author)).count
        var out =
            "Voice call transcript · \(participantCount) participant(s) · \(lines.count) line(s)\n"
        for line in lines {
            let speaker: String
            switch line.sender {
                case .autonomous(let name, let node, _):
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let agentName = (trimmed.isEmpty ? "ai" : trimmed).uppercased()
                    if let node {
                        let nodeName = aliasLookup.resolve(.node(node)).primary(.friendly)
                        speaker = "\(agentName) (\(nodeName))"
                    } else {
                        speaker = agentName
                    }
                case .node(let id):
                    speaker = aliasLookup.resolve(.node(id)).primary(.friendly)
            }
            out += "[\(time.string(from: line.timestamp))] \(speaker): \(line.text)\n"
        }
        if let maxCharacters, out.count > maxCharacters {
            out = String(out.prefix(max(0, maxCharacters - 16))) + "\n… [truncated]"
        }
        return out
    }

    private static func nextSequence(
        _ database: any Database,
        sessionID: UUID,
        author: UUID
    ) async throws -> Int {
        let last = try await KeepTalkingVoiceTranscriptLine.query(on: database)
            .filter(\.$sessionID == sessionID)
            .filter(\.$author == author)
            .sort(\.$sequence, .descending)
            .first()
        return (last?.sequence ?? -1) + 1
    }

    // MARK: - Seal

    @KeepTalkingOperation(.public)
    private static func localLeaveVoiceCall(
        _ kt: KeepTalkingClientContext,
        sessionID: UUID,
        contextID: UUID
    ) async {
        let tag = sessionID.uuidString.prefix(8)
        guard kt.voiceCalls.record(sessionID) != nil else {
            kt.onLog?(
                "[voice-transcript] local leave — no transcript record for \(tag); nothing to seal"
            )

            return
        }
        let peersOnline = kt.client.onlineNodeIDs().filter { $0 != kt.config.node }
        if peersOnline.isEmpty {
            kt.onLog?(
                "[voice-transcript] local leave — solo (no peers online); sealing \(tag)"
            )
            await sealOnLeave(kt, sessionID)

            return
        }
        try? await Task.sleep(for: .seconds(sealProbeWaitSeconds))
        kt.voiceCallPresence.retainOnline(kt.client.onlineNodeIDs())
        let others = kt.voiceCallPresence.participants(in: contextID)
            .map(\.nodeID)
            .filter { $0 != kt.config.node }
        guard others.isEmpty else {
            kt.onLog?(
                "[voice-transcript] local leave — \(others.count) peer(s) still present; not sealing \(tag)"
            )

            return
        }
        kt.onLog?(
            "[voice-transcript] local leave — no peers remain after \(Int(sealProbeWaitSeconds))s; sealing \(tag)"
        )
        await sealOnLeave(kt, sessionID)
    }

    private static func sealOnLeave(_ kt: KeepTalkingClientContext, _ sessionID: UUID) async {
        do {
            try await sealVoiceCall(sessionID: sessionID)(kt)
        } catch {
            kt.onLog?("[voice-transcript] seal failed: \(error.localizedDescription)")
        }
    }

    @KeepTalkingOperation
    private static func handleVoiceCallEndedProbe(
        _ kt: KeepTalkingClientContext,
        _ ended: KeepTalkingVoiceCallEndedPayload
    ) {
        guard ended.from != kt.config.node else { return }
        guard kt.activeVoiceSession != nil, ended.contextID == kt.config.contextID else {
            return
        }
        kt.onLog?(
            "[voice-transcript] peer \(ended.from.uuidString.prefix(8)) left; re-asserting presence (still in call)"
        )
        KeepTalkingNodesActuator.reassertActiveVoiceCall()(kt)
    }

    @KeepTalkingOperation(.public)
    private static func sweepStaleVoiceCalls(
        _ kt: KeepTalkingClientContext,
        staleness: TimeInterval = 120
    ) async {
        kt.voiceCallPresence.retainOnline(kt.client.onlineNodeIDs())
        let now = Date()
        for call in kt.voiceCalls.activeCalls() {
            let sessionID = call.id
            let peerPresent =
                kt.voiceCallPresence
                .participants(in: call.contextID)
                .contains { $0.nodeID != kt.config.node }
            if peerPresent { continue }
            do {
                let lastLine = try await KeepTalkingVoiceTranscriptLine.query(
                    on: kt.localStore.database
                )
                .filter(\.$sessionID == sessionID)
                .sort(\.$timestamp, .descending)
                .first()
                let lastActivity = lastLine?.timestamp ?? call.startedAt
                guard now.timeIntervalSince(lastActivity) >= staleness else { continue }
                kt.onLog?(
                    "[voice-transcript] stale-sweep sealing \(sessionID.uuidString.prefix(8)) idle=\(Int(now.timeIntervalSince(lastActivity)))s"
                )
                try await sealVoiceCall(sessionID: sessionID)(kt)
            } catch {
                kt.onLog?(
                    "[voice-transcript] stale-sweep failed for \(sessionID.uuidString.prefix(8)): \(error.localizedDescription)"
                )
            }
        }
    }

    @KeepTalkingOperation(.public)
    private static func sealVoiceCall(
        _ kt: KeepTalkingClientContext,
        sessionID: UUID
    ) async throws {
        guard let rec = kt.voiceCalls.record(sessionID) else {
            kt.onLog?(
                "[voice-transcript] seal skipped — no call record \(sessionID.uuidString.prefix(8))"
            )

            return
        }
        guard rec.state != .sealed else {
            kt.onLog?(
                "[voice-transcript] seal skipped — already sealed \(sessionID.uuidString.prefix(8))"
            )

            return
        }
        let lines = try await loadVoiceTranscriptLines(
            forSession: sessionID
        )(kt.database)
        let now = Date()

        guard !lines.isEmpty else {
            if kt.voiceCalls.claimSeal(id: sessionID, endedAt: now, sealedEntryID: nil) != nil {
                kt.onLog?(
                    "[voice-transcript] sealed EMPTY call \(sessionID.uuidString.prefix(8)) — nothing said"
                )
            }

            return
        }

        let entryID = sealedEntryID(for: sessionID)
        guard
            let sealed = kt.voiceCalls.claimSeal(
                id: sessionID,
                endedAt: now,
                sealedEntryID: entryID
            )
        else {
            kt.onLog?(
                "[voice-transcript] seal raced — already claimed \(sessionID.uuidString.prefix(8))"
            )

            return
        }
        let rendered = renderTranscript(record: sealed, lines: lines)
        let summary = sealSummary(record: sealed, lineCount: lines.count)
        kt.onLog?(
            "[voice-transcript] SEALED call=\(sessionID.uuidString.prefix(8)) lines=\(lines.count) participants=\(sealed.participants.count) entry=\(entryID.uuidString.prefix(8))\n\(rendered)"
        )

        guard
            try await KeepTalkingContextMessage.find(
                entryID,
                on: kt.localStore.database
            ) == nil
        else {
            kt.onLog?(
                "[voice-transcript] seal entry \(entryID.uuidString.prefix(8)) already present — skip emit"
            )

            return
        }
        do {
            try await KeepTalkingMessagingActuator.persistAndBroadcastMessage(
                summary,
                preparedAttachments: [],
                in: KeepTalkingContext(id: sealed.contextID),
                type: .voiceCallSeal(sessionID: sessionID),
                id: entryID,
                emitLocalEnvelope: true
            )(kt)
            kt.onLog?(
                "[voice-transcript] seal entry message=\(entryID.uuidString.prefix(8)) emitted"
            )
        } catch {
            kt.onLog?(
                "[voice-transcript] seal entry emit failed: \(error.localizedDescription)"
            )
        }
    }

    static func sealedEntryID(for sessionID: UUID) -> UUID {
        let key = Array("VOICE-SEAL-v1!!!".utf8)
        let s = sessionID.uuid
        let b = [
            s.0, s.1, s.2, s.3, s.4, s.5, s.6, s.7, s.8, s.9, s.10, s.11, s.12, s.13, s.14, s.15,
        ]
        var o = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { o[i] = b[i] ^ key[i] }
        return UUID(
            uuid: (
                o[0], o[1], o[2], o[3], o[4], o[5], o[6], o[7], o[8], o[9], o[10], o[11], o[12],
                o[13], o[14], o[15]
            )
        )
    }

    private static func sealSummary(record: KeepTalkingVoiceCallRecord, lineCount: Int) -> String {
        let duration = Int((record.endedAt ?? Date()).timeIntervalSince(record.startedAt))
        return
            "Voice call · \(record.participants.count) participant(s) · \(lineCount) line(s) · \(duration)s"
    }

    private static func renderTranscript(
        record: KeepTalkingVoiceCallRecord,
        lines: [KeepTalkingVoiceTranscriptLine]
    ) -> String {
        let time = DateFormatter()
        time.dateFormat = "HH:mm:ss"
        let duration = Int((record.endedAt ?? Date()).timeIntervalSince(record.startedAt))
        var out =
            "Voice call · \(record.participants.count) participant(s) · \(lines.count) line(s) · \(duration)s\n"
        for line in lines {
            out +=
                "[\(time.string(from: line.timestamp))] \(line.author.uuidString.prefix(8)): \(line.text)\n"
        }
        return out
    }
}
