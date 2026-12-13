import FluentKit
import Foundation

extension KeepTalkingMessagingActuator {
    static func normalizedSideNoteKey(_ key: String) -> String {
        key
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
    }

    // MARK: - Writes

    /// Creates or updates a note by `(context, key)`, allocating the next
    /// version and pushing the change to peers.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func upsertSideNote(
        _ kt: KeepTalkingClientContext,
        key: String,
        value: String,
        in contextID: UUID
    ) async throws -> KeepTalkingSideNoteDTO {
        let trimmedKey = normalizedSideNoteKey(key)
        guard !trimmedKey.isEmpty else {
            throw KeepTalkingClientError.invalidSideNote("key must not be empty")
        }
        guard trimmedKey.utf8.count <= KeepTalkingSideNoteLimits.maximumKeyBytes else {
            throw KeepTalkingClientError.invalidSideNote(
                "key is \(trimmedKey.utf8.count) bytes, over the \(KeepTalkingSideNoteLimits.maximumKeyBytes)-byte limit"
            )
        }
        guard value.utf8.count <= KeepTalkingSideNoteLimits.maximumValueBytes else {
            throw KeepTalkingClientError.invalidSideNote(
                "value is \(value.utf8.count) bytes, over the \(KeepTalkingSideNoteLimits.maximumValueBytes)-byte limit"
            )
        }
        try await assertLiveNoteCapacity(kt, for: trimmedKey, in: contextID)

        let dto = try await writeSideNote(
            kt,
            key: trimmedKey,
            value: value,
            isArchived: false,
            in: contextID
        )
        await publishSideNoteChange(kt, dto, in: contextID)

        return dto
    }

    private static func assertLiveNoteCapacity(
        _ kt: KeepTalkingClientContext,
        for key: String,
        in contextID: UUID
    ) async throws {
        let existing = try await KeepTalkingSideNote.query(on: kt.localStore.database)
            .filter(\.$context.$id == contextID)
            .filter(\.$key == key)
            .first()
        guard existing == nil || existing?.isArchived == true else { return }

        let liveCount = try await KeepTalkingSideNote.query(on: kt.localStore.database)
            .filter(\.$context.$id == contextID)
            .filter(\.$isArchived == false)
            .count()
        guard liveCount < KeepTalkingSideNoteLimits.maximumLiveNotes else {
            throw KeepTalkingClientError.invalidSideNote(
                "context already holds \(liveCount) notes, the maximum is \(KeepTalkingSideNoteLimits.maximumLiveNotes); archive one first"
            )
        }
    }

    /// Archives a note. The row survives as a tombstone.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func archiveSideNote(
        _ kt: KeepTalkingClientContext,
        key: String,
        in contextID: UUID
    ) async throws -> KeepTalkingSideNoteDTO? {
        let trimmedKey = normalizedSideNoteKey(key)
        let existing = try await KeepTalkingSideNote.query(on: kt.localStore.database)
            .filter(\.$context.$id == contextID)
            .filter(\.$key == trimmedKey)
            .first()
        guard existing != nil else { return nil }
        let dto = try await writeSideNote(
            kt,
            key: trimmedKey,
            value: "",
            isArchived: true,
            in: contextID
        )
        try await pruneTombstones(kt, in: contextID)
        await publishSideNoteChange(kt, dto, in: contextID)

        return dto
    }

    private static func pruneTombstones(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws {
        let tombstones = try await KeepTalkingSideNote.query(on: kt.localStore.database)
            .filter(\.$context.$id == contextID)
            .filter(\.$isArchived == true)
            .sort(\.$versionCounter, .descending)
            .all()
        guard tombstones.count > KeepTalkingSideNoteLimits.maximumTombstones else {
            return
        }
        let expired = tombstones.dropFirst(
            KeepTalkingSideNoteLimits.maximumTombstones
        )
        for tombstone in expired {
            try await tombstone.delete(on: kt.localStore.database)
        }
        kt.onLog?(
            "[side-note] pruned \(expired.count) tombstone(s) in context=\(contextID.uuidString.lowercased())"
        )
    }

    private static func writeSideNote(
        _ kt: KeepTalkingClientContext,
        key: String,
        value: String,
        isArchived: Bool,
        in contextID: UUID
    ) async throws -> KeepTalkingSideNoteDTO {
        let writer = kt.config.node
        return try await kt.localStore.database.transaction { db in
            let maximum =
                try await KeepTalkingSideNote.query(on: db)
                .filter(\.$context.$id == contextID)
                .max(\.$versionCounter) ?? 0

            if let existing = try await KeepTalkingSideNote.query(on: db)
                .filter(\.$context.$id == contextID)
                .filter(\.$key == key)
                .first()
            {
                existing.value = value
                existing.isArchived = isArchived
                existing.versionCounter = maximum + 1
                existing.versionWriter = writer
                try await existing.save(on: db)
                return KeepTalkingSideNoteDTO(existing)
            }

            let note = KeepTalkingSideNote(
                contextID: contextID,
                key: key,
                value: value,
                isArchived: isArchived,
                versionCounter: maximum + 1,
                versionWriter: writer
            )
            try await note.save(on: db)
            return KeepTalkingSideNoteDTO(note)
        }
    }

    // MARK: - Reads

    @KeepTalkingOperation
    private static func allSideNoteDTOs(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> [KeepTalkingSideNoteDTO] {
        try await KeepTalkingSideNote.query(on: kt.localStore.database)
            .filter(\.$context.$id == contextID)
            .all()
            .map(KeepTalkingSideNoteDTO.init)
            .sorted { $0.key < $1.key }
    }

    @KeepTalkingOperation
    private static func sideNoteDigest(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) async throws -> Data {
        try await sideNoteSet(kt, in: contextID).localDigest()
    }

    static func sideNoteSet(
        _ kt: KeepTalkingClientContext,
        in contextID: UUID
    ) -> KeepTalkingSyncSet<KeepTalkingSideNoteDTO, KeepTalkingSideNotePageKey> {
        KeepTalkingSyncSet(
            items: { try await allSideNoteDTOs(in: contextID)(kt) },
            cursor: { KeepTalkingSideNotePageKey($0) },
            digest: { KeepTalkingSideNoteDigest.digest(of: $0) },
            merge: { notes in
                if try await mergeSideNotes(notes, contextID: contextID)(kt) {
                    await notifySideNotesChanged(contextID)(kt)
                }
            },
            send: { notes in
                do {
                    try KeepTalkingTransferActuator.sendEnvelope(
                        KeepTalkingContextSyncEnvelope.sideNotesPush(
                            KeepTalkingContextSyncSideNotesPush(
                                context: contextID,
                                origin: kt.config.node,
                                sideNotes: notes
                            )
                        )
                    )(kt)
                } catch {
                    kt.onLog?(
                        "[side-note] push failed context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )
                }
            }
        )
    }

    // MARK: - Merge

    @discardableResult
    @KeepTalkingOperation
    private static func mergeSideNotes(
        _ kt: KeepTalkingClientContext,
        _ incoming: [KeepTalkingSideNoteDTO],
        contextID: UUID
    ) async throws -> Bool {
        guard !incoming.isEmpty else { return false }
        let changed = try await applyMergedSideNotes(kt, incoming, contextID: contextID)
        if changed {
            try await pruneTombstones(kt, in: contextID)
        }

        return changed
    }

    private static func applyMergedSideNotes(
        _ kt: KeepTalkingClientContext,
        _ incoming: [KeepTalkingSideNoteDTO],
        contextID: UUID
    ) async throws -> Bool {
        try await kt.localStore.database.transaction { db -> Bool in
            var changed = false
            let existing = try await KeepTalkingSideNote.query(on: db)
                .filter(\.$context.$id == contextID)
                .all()
            let byKey = Dictionary(
                existing.map { ($0.key, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            for dto in incoming {
                if let local = byKey[dto.key] {
                    guard dto.version > local.version else { continue }
                    local.value = dto.value ?? ""
                    local.isArchived = dto.isArchived
                    local.versionCounter = dto.versionCounter
                    local.versionWriter = dto.versionWriter
                    try await local.save(on: db)
                    changed = true
                } else {
                    let note = KeepTalkingSideNote(
                        contextID: contextID,
                        key: dto.key,
                        value: dto.value ?? "",
                        isArchived: dto.isArchived,
                        versionCounter: dto.versionCounter,
                        versionWriter: dto.versionWriter
                    )
                    try await note.save(on: db)
                    changed = true
                }
            }
            return changed
        }
    }

    // MARK: - Propagation

    private static func publishSideNoteChange(
        _ kt: KeepTalkingClientContext,
        _ dto: KeepTalkingSideNoteDTO,
        in contextID: UUID
    ) async {
        sideNoteSet(kt, in: contextID).publish([dto])
        await notifySideNotesChanged(contextID)(kt)
    }

    @KeepTalkingOperation
    private static func notifySideNotesChanged(
        _ kt: KeepTalkingClientContext,
        _ contextID: UUID
    ) async {
        kt.signals.sideNoteChanges.send(contextID)
    }
}
