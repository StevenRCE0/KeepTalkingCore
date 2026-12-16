import FluentKit
import Foundation

public enum KeepTalkingAIQueueActuator {
    /// Picks up what the last run of the app left in the queues, then starts.
    /// Only the app calls this: an extension shares the tables, not the work.
    @KeepTalkingOperation(.public)
    private static func startQueues(
        _ kt: any KeepTalkingOperationContext, _ host: KeepTalkingAIQueueHost
    ) async {
        await kt.queues.aiRunner.start(host, in: kt)
    }

    @KeepTalkingOperation(.public)
    private static func pauseQueues(_ kt: any KeepTalkingOperationContext) async {
        await kt.queues.aiRunner.pause()
    }

    @KeepTalkingOperation(.public)
    private static func enqueue(
        _ kt: any KeepTalkingOperationContext, _ entry: KeepTalkingAIQueueEntry
    ) async throws {
        try await KeepTalkingQueueActuator.enqueue(entry)(kt)
        await kt.queues.aiRunner.startWaiting(in: kt)
    }

    /// Enqueues `entry` and follows its run from the start.
    @KeepTalkingOperation(.public)
    private static func enqueueAndFollow(
        _ kt: any KeepTalkingOperationContext, _ entry: KeepTalkingAIQueueEntry
    ) async throws -> AsyncStream<KeepTalkingAIQueueEvent> {
        let events = await kt.queues.aiRunner.events(of: try entry.requireID())
        try await enqueue(kt, entry)
        return events
    }

    @KeepTalkingOperation(.public)
    private static func cancel(_ kt: any KeepTalkingOperationContext, _ id: UUID) async {
        await kt.queues.aiRunner.cancel(id, in: kt)
    }

    @KeepTalkingOperation(.public)
    private static func retry(_ kt: any KeepTalkingOperationContext, _ id: UUID) async {
        await kt.queues.aiRunner.retry(id, in: kt)
    }
}
