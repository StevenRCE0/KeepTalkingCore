import Foundation

protocol KeepTalkingDirectChannel: AnyObject, Sendable {
    func send(_ envelope: any KeepTalkingEnvelope, to nodeID: UUID) throws
    func isLinked(to nodeID: UUID) -> Bool
    func localStateChanged()
    func publishTransactions(_ transactions: [KeepTalkingDirectTransactionDTO])
    func approvalAsked(_ ask: KeepTalkingApprovalAsk)
    func approvalSettled(_ settlement: KeepTalkingApprovalSettlement)
    func requestActionCatalog(
        from nodeID: UUID,
        queries: [KeepTalkingActionCatalogQuery],
        contextID: UUID?,
        timeout: Duration
    ) async throws -> KeepTalkingActionCatalogResult
}
