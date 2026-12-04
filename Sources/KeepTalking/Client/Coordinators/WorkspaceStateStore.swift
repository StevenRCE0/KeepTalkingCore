import Foundation
import NIOConcurrencyHelpers

/// Owns the client's live workspace providers and cached lifted workspace sections.
final class WorkspaceStateStore: Sendable {
    struct State: Sendable {
        var providers: [any KeepTalkingWorkspaceProviding] = []
        var liftCache: [String: KeepTalkingWorkspaceSection] = [:]
    }

    private let state = NIOLockedValueBox(State())

    func setProviders(_ providers: [any KeepTalkingWorkspaceProviding]) {
        state.withLockedValue { $0.providers = providers }
    }

    func recordLift(
        manifest: KeepTalkingWorkspaceManifest,
        snapshot: KeepTalkingWorkspaceSnapshot
    ) {
        state.withLockedValue {
            $0.liftCache[manifest.schema] = KeepTalkingWorkspaceSection(
                manifest: manifest,
                snapshot: snapshot
            )
        }
    }

    func forgetLift(schema: String) {
        state.withLockedValue { _ = $0.liftCache.removeValue(forKey: schema) }
    }

    func providersAndUncachedLifts() -> (
        providers: [any KeepTalkingWorkspaceProviding],
        cached: [String: KeepTalkingWorkspaceSection]
    ) {
        state.withLockedValue { state in
            let providers = state.providers
            let cached = state.liftCache.filter { schema, _ in
                !providers.contains { $0.manifest.schema == schema }
            }
            return (providers, cached)
        }
    }

    func manifestsAndCached() -> (
        live: [KeepTalkingWorkspaceManifest],
        cached: [KeepTalkingWorkspaceManifest]
    ) {
        state.withLockedValue { state in
            let live = state.providers.map(\.manifest)
            let cached = state.liftCache.values.map(\.manifest).filter { cached in
                !live.contains { $0.schema == cached.schema }
            }
            return (live, cached)
        }
    }

    func provider(schema: String?) -> (any KeepTalkingWorkspaceProviding)? {
        state.withLockedValue { state in
            guard let schema else {
                return state.providers.count == 1 ? state.providers.first : nil
            }
            return state.providers.first { $0.manifest.schema == schema }
        }
    }

    func cachedLift(schema: String) -> KeepTalkingWorkspaceSection? {
        state.withLockedValue { $0.liftCache[schema] }
    }
}
