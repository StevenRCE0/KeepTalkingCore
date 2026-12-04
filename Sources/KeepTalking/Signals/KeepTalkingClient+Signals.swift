import Foundation

extension KeepTalkingClient {
    public subscript<Member>(
        dynamicMember keyPath: KeyPath<KeepTalkingClientSignals, Member>
    ) -> Member {
        signals[keyPath: keyPath]
    }
}
