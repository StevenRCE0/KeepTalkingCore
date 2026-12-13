import FluentKit
import Foundation

public enum KeepTalkingContextActuator {
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func createContext(
        _ database: any Database,
        contextID: UUID,
        named name: String? = nil,
        updatedAt: Date? = nil
    ) async throws -> KeepTalkingContext {
        let now = Date.now
        let context = KeepTalkingContext(id: contextID, updatedAt: min(updatedAt ?? now, now))
        do {
            try await context.create(on: database)
        } catch {
            guard try await KeepTalkingContext.find(contextID, on: database) != nil else {
                throw error
            }
            throw KeepTalkingClientError.contextAlreadyExists(contextID)
        }

        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedName.isEmpty {
            try await KeepTalkingNodesActuator.setAlias(
                trimmedName,
                for: .context(contextID)
            )(database)
        }

        return context
    }

    @KeepTalkingOperation
    private static func requireContext(
        _ database: any Database,
        _ contextID: UUID
    ) async throws -> KeepTalkingContext {
        guard let context = try await KeepTalkingContext.find(contextID, on: database) else {
            throw KeepTalkingClientError.missingContext(contextID)
        }
        return context
    }
}
