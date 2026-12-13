import Crypto
import Foundation

enum KeepTalkingDirectTransactionDigest {
    static func digest(of transactions: [KeepTalkingDirectTransactionDTO]) -> Data {
        var hasher = SHA256()
        for transaction in transactions.sorted(by: { $0.subject < $1.subject }) {
            hasher.update(data: Data(transaction.subject.utf8))
            hasher.update(data: Data([0]))
            withUnsafeBytes(of: Int64(transaction.versionCounter).littleEndian) {
                hasher.update(data: Data($0))
            }
            hasher.update(data: Data(transaction.versionWriter.uuidString.lowercased().utf8))
        }
        return Data(hasher.finalize())
    }
}
