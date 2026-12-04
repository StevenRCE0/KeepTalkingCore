import Foundation

/// The path-free, device-side projection of ONE declared SVO object — what the
/// MAIN / orchestration agent sees so it can plan data flow BETWEEN actions
/// without ever learning a provider-side path. Rendered from
/// `KeepTalkingActionObject` (name + direction + description) with the concrete
/// resource/path stripped by construction — that strip is the safety of the
/// two-view split (a compromised orchestrator prompt can't name a provider path
/// because none is rendered device-side).
public struct KeepTalkingObjectContract: Codable, Sendable {
    public var name: String
    public var direction: KeepTalkingResourceDirection
    public var description: String
    public var isFile: Bool

    public init(
        name: String,
        direction: KeepTalkingResourceDirection,
        description: String,
        isFile: Bool
    ) {
        self.name = name
        self.direction = direction
        self.description = description
        self.isFile = isFile
    }
}

/// The result of binding an action's declared objects to CONCRETE resources at
/// call time, on the PROVIDER, for ONE run — the bridge from the declared SVO
/// "O" (`KeepTalkingActionObject`) to the resolved `KTResourceManifest`. Built by
/// `KeepTalkingIOManager.prepareCallBinding(...)` between staging and executor
/// invocation, replacing the ad-hoc positional candidate loop.
///
/// Lives ONLY on the provider for the duration of the run and never crosses the
/// wire — remote callers see `KeepTalkingObjectContract`, never these paths.
public struct KTCallBinding: Sendable {

    /// A declared object resolved to a concrete local path for this run.
    public struct BoundObject: Sendable {
        public var objectName: String?
        public var id: UUID
        public var kind: KTResourceManifest.Kind
        public var path: URL
        public var direction: KeepTalkingResourceDirection
        public var displayName: String
        public var isDirectory: Bool

        public init(
            objectName: String?,
            id: UUID,
            kind: KTResourceManifest.Kind,
            path: URL,
            direction: KeepTalkingResourceDirection,
            displayName: String,
            isDirectory: Bool
        ) {
            self.objectName = objectName
            self.id = id
            self.kind = kind
            self.path = path
            self.direction = direction
            self.displayName = displayName
            self.isDirectory = isDirectory
        }

        public var manifestCandidate: KTResourceManifest.Candidate {
            KTResourceManifest.Candidate(
                kind: kind,
                id: id,
                path: path,
                direction: KTResourceManifest.Direction(direction),
                displayName: displayName,
                isDirectory: isDirectory,
                objectName: objectName
            )
        }
    }

    /// A directory to grant in the sandbox policy with a specific direction.
    public struct GrantedDirectory: Sendable {
        public var url: URL
        public var direction: KeepTalkingResourceDirection

        public init(url: URL, direction: KeepTalkingResourceDirection) {
            self.url = url
            self.direction = direction
        }
    }

    public var inputs: [BoundObject]

    public var outputs: [BoundObject]

    public var grantedDirectories: [String: GrantedDirectory]

    public init(
        inputs: [BoundObject],
        outputs: [BoundObject],
        grantedDirectories: [String: GrantedDirectory]
    ) {
        self.inputs = inputs
        self.outputs = outputs
        self.grantedDirectories = grantedDirectories
    }
}
