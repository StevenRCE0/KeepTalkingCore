//
//  KeepTalkingActionCall.swift
//  KeepTalking
//
//  Created by 砚渤 on 24/02/2026.
//

import Foundation
import MCP

public struct KeepTalkingActionCall: Codable, Sendable {
    public var action: UUID
    public var arguments: [String: Value]
    public var metadata: Metadata
    public var inputTransfers: [KeepTalkingOneTimeBlobRef]?
    public var inputHandles: [UUID]?
    public var outputHandles: [KeepTalkingActionOutputHandle]?

    public init(
        action: UUID,
        arguments: [String: Value] = [:],
        metadata: Metadata = .init(),
        inputTransfers: [KeepTalkingOneTimeBlobRef]? = nil,
        inputHandles: [UUID]? = nil,
        outputHandles: [KeepTalkingActionOutputHandle]? = nil
    ) {
        self.action = action
        self.arguments = arguments
        self.metadata = metadata
        self.inputTransfers = inputTransfers
        self.inputHandles = inputHandles
        self.outputHandles = outputHandles
    }
}

/// A caller-allocated OUTPUT the caller expects a call to produce. The caller mints
/// `id` (track + re-feed as a later call's input — A→B chaining), chooses
/// `persistence` (durable synced attachment vs private ephemeral OTB), and sets
/// `multiple` (resolves to 0..N files, not just one). Symmetric to
/// `KeepTalkingActionCall.inputHandles`. Deliberately has NO `isDirectory`: a
/// transferred output is always a file; "many files" is `multiple`, and local
/// directories are sandbox grants, not outputs.
public struct KeepTalkingActionOutputHandle: Codable, Sendable, Equatable {
    /// Where a produced output is delivered.
    public enum Persistence: String, Codable, Sendable {
        /// Durable, broadcast/synced, immutable context attachment.
        case attachment
        /// Private, point-to-point, ephemeral one-time blob (no record, no broadcast).
        case otb
    }
    public var id: UUID
    public var name: String
    public var persistence: Persistence
    public var multiple: Bool

    public init(
        id: UUID = UUID.v7(),
        name: String,
        persistence: Persistence,
        multiple: Bool = false
    ) {
        self.id = id
        self.name = name
        self.persistence = persistence
        self.multiple = multiple
    }
}

public struct KeepTalkingActionCallRequest: Codable, Sendable {
    public var id: UUID
    public var contextID: UUID
    public var callerNodeID: UUID
    public var targetNodeID: UUID
    public var call: KeepTalkingActionCall

    public init(
        id: UUID = UUID.v7(),
        contextID: UUID,
        callerNodeID: UUID,
        targetNodeID: UUID,
        call: KeepTalkingActionCall
    ) {
        self.id = id
        self.contextID = contextID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.call = call
    }
}

public struct KeepTalkingActionCallActivity: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case success
        case failure
    }

    public enum Phase: Sendable, Equatable {
        case began
        /// The call finished. `.failure` covers an error result, a thrown
        /// delivery error and a cancellation alike.
        case ended(Outcome)

        public var isEnded: Bool {
            if case .ended = self { return true }
            return false
        }
    }

    public let requestID: UUID
    public let contextID: UUID
    public let actionID: UUID
    public let callerNodeID: UUID
    public let targetNodeID: UUID
    public let phase: Phase

    public init(
        requestID: UUID,
        contextID: UUID,
        actionID: UUID,
        callerNodeID: UUID,
        targetNodeID: UUID,
        phase: Phase
    ) {
        self.requestID = requestID
        self.contextID = contextID
        self.actionID = actionID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.phase = phase
    }

    init(request: KeepTalkingActionCallRequest, phase: Phase) {
        self.init(
            requestID: request.id,
            contextID: request.contextID,
            actionID: request.call.action,
            callerNodeID: request.callerNodeID,
            targetNodeID: request.targetNodeID,
            phase: phase
        )
    }
}

public struct KeepTalkingActionCallResult: Codable, Sendable {
    public var requestID: UUID
    public var contextID: UUID
    public var callerNodeID: UUID
    public var targetNodeID: UUID
    public var actionID: UUID
    public var content: [Tool.Content]
    public var isError: Bool
    public var errorMessage: String?
    public var outputTransfers: [KeepTalkingOneTimeBlobRef]?
    public var producedResources: [KTResourceManifest.AgentResource]?
    public var elucidations: [String]?

    public init(
        requestID: UUID,
        contextID: UUID,
        callerNodeID: UUID,
        targetNodeID: UUID,
        actionID: UUID,
        content: [Tool.Content] = [],
        isError: Bool = false,
        errorMessage: String? = nil,
        outputTransfers: [KeepTalkingOneTimeBlobRef]? = nil,
        producedResources: [KTResourceManifest.AgentResource]? = nil,
        elucidations: [String]? = nil
    ) {
        self.requestID = requestID
        self.contextID = contextID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.actionID = actionID
        self.content = content
        self.isError = isError
        self.errorMessage = errorMessage
        self.outputTransfers = outputTransfers
        self.producedResources = producedResources
        self.elucidations = elucidations
    }
}

// MARK: - Agent Turn Continuation

/// Response sent from node B back to node A when a remote user fulfils
/// (or rejects) a suspended agent turn continuation.
public struct KeepTalkingAgentTurnContinuationResponse: Codable, Sendable, KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedAgentTurnContinuationResponse }
    public var targetPeerNodeID: UUID? { originNodeID }
    public var transportContextID: UUID? { contextID }
    public var continuationMessageID: UUID
    public var agentTurnID: UUID
    public var contextID: UUID
    public var responderNodeID: UUID
    public var originNodeID: UUID
    public var state: KeepTalkingContextMessage.AgentTurnContinuationState
    public var encryptedPayload: Data
    public var plainTextHint: String?

    public init(
        continuationMessageID: UUID,
        agentTurnID: UUID,
        contextID: UUID,
        responderNodeID: UUID,
        originNodeID: UUID,
        state: KeepTalkingContextMessage.AgentTurnContinuationState,
        encryptedPayload: Data,
        plainTextHint: String? = nil
    ) {
        self.continuationMessageID = continuationMessageID
        self.agentTurnID = agentTurnID
        self.contextID = contextID
        self.responderNodeID = responderNodeID
        self.originNodeID = originNodeID
        self.state = state
        self.encryptedPayload = encryptedPayload
        self.plainTextHint = plainTextHint
    }
}

public enum KeepTalkingRequestAckKind: String, Codable, Sendable {
    case actionCall
}

public enum KeepTalkingRequestAckState: String, Codable, Sendable {
    case received
    case accepted
    case rejected
}

public struct KeepTalkingRequestAck: Codable, Sendable {
    public var requestID: UUID
    public var contextID: UUID
    public var callerNodeID: UUID
    public var targetNodeID: UUID
    public var kind: KeepTalkingRequestAckKind
    public var state: KeepTalkingRequestAckState
    public var actionID: UUID?
    public var message: String?

    public init(
        requestID: UUID,
        contextID: UUID,
        callerNodeID: UUID,
        targetNodeID: UUID,
        kind: KeepTalkingRequestAckKind,
        state: KeepTalkingRequestAckState,
        actionID: UUID? = nil,
        message: String? = nil
    ) {
        self.requestID = requestID
        self.contextID = contextID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.kind = kind
        self.state = state
        self.actionID = actionID
        self.message = message
    }
}

public enum KeepTalkingActionCatalogQueryKind: String, Codable, Sendable {
    case mcpTools
    case skillMetadata
    case skillFile
    case filesystemTools
    /// The Catalogue kind behind a `.plugin` instance — the counterpart of
    /// `mcpTools` for plugin-backed actions.
    case pluginKind
}

public struct KeepTalkingActionCatalogQuery: Codable, Sendable {
    public var actionID: UUID
    public var kind: KeepTalkingActionCatalogQueryKind
    public var arguments: [String: Value]?

    public init(
        actionID: UUID,
        kind: KeepTalkingActionCatalogQueryKind,
        arguments: [String: Value]? = nil
    ) {
        self.actionID = actionID
        self.kind = kind
        self.arguments = arguments
    }
}

public struct KeepTalkingActionCatalogRequest: Codable, Sendable {
    public var id: UUID
    public var contextID: UUID
    public var callerNodeID: UUID
    public var targetNodeID: UUID
    public var queries: [KeepTalkingActionCatalogQuery]

    public init(
        id: UUID = UUID.v7(),
        contextID: UUID,
        callerNodeID: UUID,
        targetNodeID: UUID,
        queries: [KeepTalkingActionCatalogQuery]
    ) {
        self.id = id
        self.contextID = contextID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.queries = queries
    }
}

public struct KeepTalkingActionCatalogMCPTool: Codable, Sendable {
    public var name: String
    public var description: String?
    public var inputSchema: Value?

    public init(
        name: String,
        description: String? = nil,
        inputSchema: Value? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// A Catalogue kind as its owner declares it — the inspection-time answer to
/// "what arguments does this remote plugin tool actually take?".
///
/// The kind's `inputSchema` is deliberately absent from the advertised
/// `PayloadSummary`: baking it into every status broadcast would bloat the
/// envelope and go stale between advertisements. Callers register the
/// permissive parameter shape from the advertisement and retrieve the real
/// declaration here, on demand, from the node that actually holds the plugin —
/// exactly how `mcpTools` serves a remote MCP server's schemas.
public struct KeepTalkingActionCatalogPluginKind: Codable, Sendable {
    public var declaration: KTPPKindDeclaration
    public var isAvailable: Bool

    public init(declaration: KTPPKindDeclaration, isAvailable: Bool) {
        self.declaration = declaration
        self.isAvailable = isAvailable
    }
}

public struct KeepTalkingActionCatalogSkillMetadata: Codable, Sendable {
    public var name: String
    public var directoryPath: String
    public var manifestPath: String
    public var manifestMetadata: [String: String]
    public var referencesFiles: [String]
    public var scripts: [String]
    public var assets: [String]
    public var manifestPreview: String

    public init(
        name: String,
        directoryPath: String,
        manifestPath: String,
        manifestMetadata: [String: String] = [:],
        referencesFiles: [String] = [],
        scripts: [String] = [],
        assets: [String] = [],
        manifestPreview: String = ""
    ) {
        self.name = name
        self.directoryPath = directoryPath
        self.manifestPath = manifestPath
        self.manifestMetadata = manifestMetadata
        self.referencesFiles = referencesFiles
        self.scripts = scripts
        self.assets = assets
        self.manifestPreview = manifestPreview
    }
}

public struct KeepTalkingActionCatalogSkillFile: Codable, Sendable {
    public var path: String
    public var content: String
    public var maxCharacters: Int
    public var truncated: Bool

    public init(
        path: String,
        content: String,
        maxCharacters: Int,
        truncated: Bool
    ) {
        self.path = path
        self.content = content
        self.maxCharacters = maxCharacters
        self.truncated = truncated
    }
}

public struct KeepTalkingActionCatalogItemResult: Codable, Sendable {
    public var actionID: UUID
    public var kind: KeepTalkingActionCatalogQueryKind
    public var mcpTools: [KeepTalkingActionCatalogMCPTool]
    public var skillMetadata: KeepTalkingActionCatalogSkillMetadata?
    public var skillFile: KeepTalkingActionCatalogSkillFile?
    public var filesystemTools: [KeepTalkingFilesystemTool]
    public var pluginKind: KeepTalkingActionCatalogPluginKind?
    public var isError: Bool
    public var errorMessage: String?

    public init(
        actionID: UUID,
        kind: KeepTalkingActionCatalogQueryKind,
        mcpTools: [KeepTalkingActionCatalogMCPTool] = [],
        skillMetadata: KeepTalkingActionCatalogSkillMetadata? = nil,
        skillFile: KeepTalkingActionCatalogSkillFile? = nil,
        filesystemTools: [KeepTalkingFilesystemTool] = [],
        pluginKind: KeepTalkingActionCatalogPluginKind? = nil,
        isError: Bool = false,
        errorMessage: String? = nil
    ) {
        self.actionID = actionID
        self.kind = kind
        self.mcpTools = mcpTools
        self.skillMetadata = skillMetadata
        self.skillFile = skillFile
        self.filesystemTools = filesystemTools
        self.pluginKind = pluginKind
        self.isError = isError
        self.errorMessage = errorMessage
    }
}

public struct KeepTalkingActionCatalogResult: Codable, Sendable {
    public var requestID: UUID
    public var contextID: UUID
    public var callerNodeID: UUID
    public var targetNodeID: UUID
    public var items: [KeepTalkingActionCatalogItemResult]
    public var isError: Bool
    public var errorMessage: String?

    public init(
        requestID: UUID,
        contextID: UUID,
        callerNodeID: UUID,
        targetNodeID: UUID,
        items: [KeepTalkingActionCatalogItemResult] = [],
        isError: Bool = false,
        errorMessage: String? = nil
    ) {
        self.requestID = requestID
        self.contextID = contextID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.items = items
        self.isError = isError
        self.errorMessage = errorMessage
    }
}
