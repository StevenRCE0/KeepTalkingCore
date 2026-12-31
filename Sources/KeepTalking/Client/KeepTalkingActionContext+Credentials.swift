import FluentKit
import Foundation
import MCP
import NIOConcurrencyHelpers

extension KeepTalkingActionContext {
    /// Installs a factory supplying a per-action `HTTPClientAuthorizer` so the MCP
    /// transport performs OAuth in-protocol (driven by 401/403 challenges) instead
    /// of a bespoke preflight gate. The provider is invoked with the action ID and
    /// the HTTP MCP endpoint, and returns the authorizer (or nil to skip).
    public func setMCPAuthorizerProvider(
        _ provider: (@Sendable (UUID, URL) async -> (any HTTPClientAuthorizer)?)?
    ) async {
        await mcpManager.setAuthorizerProvider(provider)
    }

    public func mcpSignInRequirement(
        url: URL,
        headers: [String: String]
    ) async throws -> OAuthConfiguration.AccessTokenProviderContext? {
        try await mcpManager.signInRequirement(url: url, headers: headers)
    }

    // MARK: - HTTP MCP credentials

    /// Persists the keychain-only credentials (request headers + client secret)
    /// for an HTTP MCP action. Never written to the action's database payload.
    public func storeMCPCredentials(
        actionID: UUID,
        _ credentials: KeepTalkingMCPCredentials
    ) async throws {
        try await mcpCredentialStore.store(credentials, actionID: actionID)
    }

    /// Reads the stored credentials for an HTTP MCP action, or `nil` if none.
    public func loadMCPCredentials(
        actionID: UUID
    ) async throws -> KeepTalkingMCPCredentials? {
        try await mcpCredentialStore.load(actionID: actionID)
    }

    /// Updates only the OAuth client secret for an action, preserving headers.
    public func setMCPClientSecret(
        actionID: UUID,
        _ secret: String?
    ) async throws {
        try await mcpCredentialStore.setClientSecret(secret, actionID: actionID)
    }

    /// Removes any stored credentials for an HTTP MCP action.
    public func deleteMCPCredentials(actionID: UUID) async throws {
        try await mcpCredentialStore.delete(actionID: actionID)
    }

    #if os(macOS)
    /// Runs the ACP `initialize` handshake against a bundle's command without
    /// saving anything, so the add/edit form can verify the agent when the owner
    /// clicks Done. Throws with the agent's stderr when the command is wrong or
    /// is not an ACP agent; otherwise reports how the agent authenticates and
    /// what a session lets you configure (model, effort, …).
    public func preflightACPAgent(
        bundle: KeepTalkingACPBundle
    ) async throws -> KeepTalkingACPAgentProbe {
        try await acpManager.preflightInitialize(bundle: bundle)
    }
    #endif

    // MARK: - ACP agent credentials

    /// Persists the keychain-only credentials (secret environment + the auth
    /// method last used) for an ACP action. Never written to the action's
    /// database payload, and never synced to peers.
    public func storeACPCredentials(
        actionID: UUID,
        _ credentials: KeepTalkingACPCredentials
    ) async throws {
        try await acpCredentialStore.store(credentials, actionID: actionID)
    }

    /// Reads the stored credentials for an ACP action, or `nil` if none.
    public func loadACPCredentials(
        actionID: UUID
    ) async throws -> KeepTalkingACPCredentials? {
        try await acpCredentialStore.load(actionID: actionID)
    }

    /// Forgets the remembered auth method so the next call re-prompts, leaving
    /// the stored environment intact. The ACP equivalent of signing out.
    public func clearACPAuthMethod(actionID: UUID) async throws {
        try await acpCredentialStore.setMethodID(nil, actionID: actionID)
    }

    /// Removes any stored credentials for an ACP action.
    public func deleteACPCredentials(actionID: UUID) async throws {
        try await acpCredentialStore.delete(actionID: actionID)
    }
}
