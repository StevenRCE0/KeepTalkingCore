import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What `<relay>/kt/sfu` says about the SFU behind a relay, so apps configure
/// only the relay's URL.
struct KeepTalkingSFUInfo: Decodable, Sendable {
    enum Compatibility: Equatable {
        case matches
        case clientOutdated
        case relayOutdated
    }

    let sfu: String
    /// `nil` from relays older than `sfu/3`.
    let version: Int?
    let qadPort: UInt16?

    enum CodingKeys: String, CodingKey {
        case sfu, version
        case qadPort = "qad_port"
    }

    var compatibility: Compatibility {
        let version = version ?? 0
        if version == KeepTalkingIrohSFUFrame.version { return .matches }
        return version > KeepTalkingIrohSFUFrame.version ? .clientOutdated : .relayOutdated
    }

    enum LookupError: LocalizedError {
        case badRelayURL(String)
        case status(URL, Int)

        var errorDescription: String? {
            switch self {
                case .badRelayURL(let url): "bad relay URL \(url)"
                case .status(let url, let status): "\(url) answered \(status)"
            }
        }
    }

    static func fetch(relayURL: String) async throws -> Self {
        guard let base = URL(string: relayURL) else { throw LookupError.badRelayURL(relayURL) }
        let url = base.appendingPathComponent("kt").appendingPathComponent("sfu")
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw LookupError.status(url, status) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}
