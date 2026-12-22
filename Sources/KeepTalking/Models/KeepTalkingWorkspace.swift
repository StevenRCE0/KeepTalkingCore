import Foundation

public enum KeepTalkingWorkspaceKind: String, Codable, Sendable, Equatable {
    case canvas
    case document
    case timeline
    case board
    case map
    case custom
}

public struct KeepTalkingWorkspaceSnapshotRequest: Codable, Sendable, Equatable {
    public var around: [String]
    public var tokenBudget: Int

    public init(around: [String] = [], tokenBudget: Int) {
        self.around = around
        self.tokenBudget = tokenBudget
    }
}

public struct KeepTalkingWorkspaceStats: Codable, Sendable, Equatable {
    public var totalElements = 0
    public var groups = 0
    public var connections = 0
    public var omittedElements = 0
    public var visibleElements: Int?
    public var selectedElements: Int?

    public init(
        totalElements: Int = 0,
        groups: Int = 0,
        connections: Int = 0,
        omittedElements: Int = 0,
        visibleElements: Int? = nil,
        selectedElements: Int? = nil
    ) {
        self.totalElements = totalElements
        self.groups = groups
        self.connections = connections
        self.omittedElements = omittedElements
        self.visibleElements = visibleElements
        self.selectedElements = selectedElements
    }

    public var summaryLine: String {
        var parts = ["\(totalElements) elements", "\(groups) groups", "\(connections) connections"]
        if let visibleElements { parts.append("\(visibleElements) visible") }
        if let selectedElements { parts.append("\(selectedElements) selected") }
        if omittedElements > 0 { parts.append("\(omittedElements) left out of this snapshot") }
        return parts.joined(separator: ", ")
    }
}

public struct KeepTalkingWorkspaceSnapshot: Codable, Sendable, Equatable {
    public var stats: KeepTalkingWorkspaceStats
    public var text: String
    /// When the state it was read from was saved; nil when it was read from an open page.
    public var savedAt: Date?

    public init(stats: KeepTalkingWorkspaceStats, text: String, savedAt: Date? = nil) {
        self.stats = stats
        self.text = text
        self.savedAt = savedAt
    }

    var freshnessLine: String {
        guard let savedAt else {
            return "This is the workspace as it is right now, not history; it is read again every turn."
        }
        return
            "The workspace is not open on this device: this is its state as last saved here, at \(savedAt.formatted(.iso8601))."
    }
}

public struct KeepTalkingWorkspaceManifest: Codable, Sendable, Equatable {
    public var title: String
    public var kind: KeepTalkingWorkspaceKind
    public var schema: String
    public var mutations: [String]
    public var mutationGuide: String?

    public init(
        title: String,
        kind: KeepTalkingWorkspaceKind,
        schema: String,
        mutations: [String] = [],
        mutationGuide: String? = nil
    ) {
        self.title = title
        self.kind = kind
        self.schema = schema
        self.mutations = mutations
        self.mutationGuide = mutationGuide
    }
}

public struct KeepTalkingWorkspaceMutation: Codable, Sendable, Equatable {
    public var operation: String
    public var payloadJSON: String
    public var targetElementID: String?
}

public struct KeepTalkingWorkspaceMutationResult: Codable, Sendable, Equatable {
    public var applied: Int
    public var failed: Int
    public var createdElementIDs: [String]
    public var errors: [String]

    public init(applied: Int, failed: Int, createdElementIDs: [String] = [], errors: [String] = []) {
        self.applied = applied
        self.failed = failed
        self.createdElementIDs = createdElementIDs
        self.errors = errors
    }
}

public enum KeepTalkingWorkspaceError: Error, LocalizedError {
    case readOnly(schema: String)
    case nothingSaved(schema: String)
    case noWorkspace(schema: String?)
    case resourceNotFound(String)
    case resourceNotReady(String)
    case resourceUnsupported(String, mimeType: String)

    public var errorDescription: String? {
        switch self {
            case .readOnly(let schema): return "The \(schema) workspace accepts no mutations."
            case .nothingSaved(let schema):
                return "Nothing of the \(schema) workspace is saved on this device yet."
            case .noWorkspace(let schema):
                return schema.map { "No workspace with schema \($0)." } ?? "Name one workspace by its schema."
            case .resourceNotFound(let handle): return "No attachment \(handle) in this context."
            case .resourceNotReady(let handle): return "Attachment \(handle) has not arrived on this node yet."
            case .resourceUnsupported(let handle, let mimeType):
                return "Attachment \(handle) is \(mimeType); only images can go into a workspace."
        }
    }
}

public struct KeepTalkingWorkspaceResource: Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var mimeType: String
    public var dataURL: String

    public static let imageTarget = KeepTalkingImageEncodingTarget(
        maxPixelSize: 2048,
        maxBytes: 6 * 1024 * 1024,
        acceptedMIMETypes: AIImageInputPolicy.commonMIMETypes
    )

    public var jsonObject: [String: Any] {
        ["id": id.uuidString.lowercased(), "name": name, "mimeType": mimeType, "dataURL": dataURL]
    }
}

public struct KeepTalkingWorkspaceSection: Sendable, Equatable {
    public var manifest: KeepTalkingWorkspaceManifest
    public var snapshot: KeepTalkingWorkspaceSnapshot
}

public protocol KeepTalkingWorkspaceProviding: Sendable {
    var manifest: KeepTalkingWorkspaceManifest { get }
    func snapshot(_ request: KeepTalkingWorkspaceSnapshotRequest) async throws -> KeepTalkingWorkspaceSnapshot
    func applyMutations(_ mutations: [KeepTalkingWorkspaceMutation]) async throws -> KeepTalkingWorkspaceMutationResult
}

extension KeepTalkingWorkspaceProviding {
    public func applyMutations(_ mutations: [KeepTalkingWorkspaceMutation]) async throws
        -> KeepTalkingWorkspaceMutationResult
    {
        throw KeepTalkingWorkspaceError.readOnly(schema: manifest.schema)
    }
}

public struct KeepTalkingWorkspacePromptPolicy: Sendable, Equatable {
    public var totalTokenBudget = 4000

    public static let `default` = KeepTalkingWorkspacePromptPolicy()

    public func perProviderBudget(providerCount: Int) -> Int {
        guard providerCount > 0 else { return totalTokenBudget }
        return totalTokenBudget / providerCount
    }
}

public struct KeepTalkingWorkspaceViewport: Codable, Sendable, Equatable {
    public var centerX: Double
    public var centerY: Double
    public var zoom: Double
    public var selectedElementIDs: [String]
    public var timestamp: UInt64

    public init(centerX: Double, centerY: Double, zoom: Double, selectedElementIDs: [String] = [], timestamp: UInt64) {
        self.centerX = centerX
        self.centerY = centerY
        self.zoom = zoom
        self.selectedElementIDs = selectedElementIDs
        self.timestamp = timestamp
    }
}

public struct KeepTalkingWorkspaceExport: Sendable, Equatable {
    public var data: Data
    public var mimeType: String
    public var pathExtension: String

    public init(data: Data, mimeType: String, pathExtension: String) {
        self.data = data
        self.mimeType = mimeType
        self.pathExtension = pathExtension
    }
}

public enum KeepTalkingWorkspaceFollowMode: Sendable, Equatable {
    case free
    case broadcasting
    case following(UUID)
}

public struct KeepTalkingWorkspaceStage: Codable, Sendable, Equatable {
    public var schema: String
    public var holder: UUID
    public var blobID: String
    public var mimeType: String
    public var updatedAt = Date()
}

public struct KeepTalkingWorkspacePendingStage: Sendable, Equatable {
    public let stage: KeepTalkingWorkspaceStage
    public let data: Data
}

public struct KeepTalkingWorkspaceChange: Sendable, Equatable {
    public let contextID: UUID
    public let schema: String
    public let origin: UUID
    public let change: Data
}

public struct KeepTalkingWorkspaceViewportUpdate: Sendable, Equatable {
    public let contextID: UUID
    public let schema: String
    public let from: UUID
    public let state: KeepTalkingWorkspaceViewport
}

public struct KeepTalkingContextWorkspaceRecord: Codable, Sendable, Equatable, Identifiable {
    public var schema: String
    public var title: String
    public var kind: KeepTalkingWorkspaceKind
    public var provider: String
    public var addedBy: UUID
    public var updatedAt = Date()
    public var isRemoved = false

    public var id: String { schema }
}
