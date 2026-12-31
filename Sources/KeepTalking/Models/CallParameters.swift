import FluentKit
import Foundation

/// The arguments an approval card asks about, as this device may read them. The card itself only carries them
/// sealed, and this row never leaves the device; it goes when the card's message does.
final class KeepTalkingCallParameters: Model, @unchecked Sendable {
    static let schema = "kt_call_parameters"

    @ID(custom: "message", generatedBy: .user)
    var id: UUID?

    @Field(key: "parameters")
    var parameters: [String: String]

    init() {}

    init(messageID: UUID, parameters: [String: String]) {
        self.id = messageID
        self.parameters = parameters
    }
}
