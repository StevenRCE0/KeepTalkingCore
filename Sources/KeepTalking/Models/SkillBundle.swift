//
//  SkillBundle.swift
//  KeepTalking
//
//  Created by 砚渤 on 28/02/2026.
//

import Foundation

public struct KeepTalkingSkillBundle: KeepTalkingActionBundle {
    public var id: UUID
    public var name: String
    public var indexDescription: String
    public var directory: URL?
    public var parameters: [String: String]
    public var toolsAnalysed: Bool
    public var requiredEnv: [String]
    public var requiredDirectories: [String]
    public var requiredFiles: [String]
    public var requiredNetworkHosts: [String]
    public var grantedNetworkHosts: [String]
    public var setupNetworkHosts: [String]
    public var grantedSetupNetworkHosts: [String]

    public init(
        id: UUID = UUID.v7(),
        name: String,
        indexDescription: String,
        directory: URL? = nil,
        parameters: [String: String] = [:],
        toolsAnalysed: Bool = false,
        requiredEnv: [String] = [],
        requiredDirectories: [String] = [],
        requiredFiles: [String] = [],
        requiredNetworkHosts: [String] = [],
        grantedNetworkHosts: [String] = [],
        setupNetworkHosts: [String] = [],
        grantedSetupNetworkHosts: [String] = []
    ) {
        self.id = id
        self.name = name
        self.indexDescription = indexDescription
        self.directory = directory
        self.parameters = parameters
        self.toolsAnalysed = toolsAnalysed
        self.requiredEnv = requiredEnv
        self.requiredDirectories = requiredDirectories
        self.requiredFiles = requiredFiles
        self.requiredNetworkHosts = requiredNetworkHosts
        self.grantedNetworkHosts = grantedNetworkHosts
        self.setupNetworkHosts = setupNetworkHosts
        self.grantedSetupNetworkHosts = grantedSetupNetworkHosts
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, indexDescription, directory, parameters, toolsAnalysed,
            requiredEnv, requiredDirectories, requiredFiles,
            requiredNetworkHosts, grantedNetworkHosts,
            setupNetworkHosts, grantedSetupNetworkHosts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID.v7()
        self.name = try c.decode(String.self, forKey: .name)
        self.indexDescription = (try? c.decode(String.self, forKey: .indexDescription)) ?? ""
        self.directory = try? c.decode(URL.self, forKey: .directory)
        self.parameters = (try? c.decode([String: String].self, forKey: .parameters)) ?? [:]
        self.toolsAnalysed = (try? c.decode(Bool.self, forKey: .toolsAnalysed)) ?? false
        self.requiredEnv = (try? c.decode([String].self, forKey: .requiredEnv)) ?? []
        self.requiredDirectories = (try? c.decode([String].self, forKey: .requiredDirectories)) ?? []
        self.requiredFiles = (try? c.decode([String].self, forKey: .requiredFiles)) ?? []
        self.requiredNetworkHosts = (try? c.decode([String].self, forKey: .requiredNetworkHosts)) ?? []
        self.grantedNetworkHosts = (try? c.decode([String].self, forKey: .grantedNetworkHosts)) ?? []
        self.setupNetworkHosts = (try? c.decode([String].self, forKey: .setupNetworkHosts)) ?? []
        self.grantedSetupNetworkHosts = (try? c.decode([String].self, forKey: .grantedSetupNetworkHosts)) ?? []
    }
}

extension KeepTalkingSkillBundle {
    /// Replaces every `{{KEY}}` occurrence in `text` with its value from `parameters`.
    public func applying(to text: String) -> String {
        parameters.reduce(text) { result, pair in
            result.replacingOccurrences(of: "{{\(pair.key)}}", with: pair.value)
        }
    }

    /// Returns the unique `{{KEY}}` placeholder names found in `text`, in order of first appearance.
    public static func parameterNames(in text: String) -> [String] {
        var names: [String] = []
        var search = text[...]
        while let open = search.range(of: "{{"),
            let close = search[open.upperBound...].range(of: "}}")
        {
            let name = String(search[open.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            if !name.isEmpty && !names.contains(name) {
                names.append(name)
            }
            search = search[close.upperBound...]
        }
        return names
    }
}
