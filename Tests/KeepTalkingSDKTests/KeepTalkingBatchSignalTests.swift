import Foundation
import Observation
import Testing

@testable import KeepTalkingSDK

struct KeepTalkingBatchSignalTests {
    @Test("a subscriber gets every entry first, then only the entries that changed together")
    func batchesHoldWhatChanged() async {
        let signal = KeepTalkingBatchSignal<String, Int>()
        signal.send(["a": 1, "b": 2], order: ["a", "b"])
        let batches = SignalRecorder<[String: Int?]>()
        signal.observe(batches.record)

        signal.send(["b": 3])
        signal.send(["a": 1, "b": 3])
        signal.send(["a": nil, "c": 4, "b": 3])

        await batches.waitForCount(3)
        await batches.settle()
        #expect(batches.snapshot == [["a": 1, "b": 2], ["b": 3], ["a": nil, "c": 4]])
        #expect(signal.keys == ["b", "c"])
        #expect(signal.current == [3, 4])
        #expect(signal.version == 3)
    }

    @Test("applying the batches in order gives the current entries")
    func batchesRebuildTheEntries() async {
        let signal = KeepTalkingBatchSignal<Int, String>()
        let rebuilt = SignalRecorder<[Int: String]>()
        signal.observe { batch in
            var entries = rebuilt.snapshot.last ?? [:]
            for (key, value) in batch { entries[key] = value }
            rebuilt.record(entries)
        }

        signal.send([1: "one", 2: "two"])
        signal.mutate(2) { $0 = "deux" }
        signal.mutate(3) { $0 = "three" }
        signal.mutate(1) { $0 = nil }

        await rebuilt.waitForCount(5)
        #expect(rebuilt.snapshot.last == [2: "deux", 3: "three"])
        #expect(Set(signal.current) == ["deux", "three"])
    }

    @Test("a reader of one entry is woken by that entry alone; readers of the keys and of everything by theirs")
    func entriesAreObservedAlone() {
        let signal = KeepTalkingBatchSignal<String, Int>()
        signal.send(["a": 1, "b": 2], order: ["a", "b"])
        let woken = SignalRecorder<String>()
        func watch(_ name: String, _ read: () -> Void) {
            withObservationTracking(read) { woken.record(name) }
        }
        watch("a") { _ = signal["a"] }
        watch("keys") { _ = signal.keys }
        watch("all") { _ = signal.current }

        signal.send(["b": 3])
        #expect(woken.snapshot == ["all"])

        signal.send(["a": 5])
        #expect(woken.snapshot == ["all", "a"])

        watch("missing") { _ = signal["c"] }
        watch("b") { _ = signal["b"] }
        signal.send(["c": 9, "b": nil])
        #expect(Set(woken.snapshot.dropFirst(2)) == ["missing", "b", "keys"])
    }

    @Test("an entry's own signal sends its values, then nil when it goes")
    func entriesAreSignals() async throws {
        let signal = KeepTalkingBatchSignal<String, Int>()
        signal.send(["a": 1])
        let values = SignalRecorder<Int?>()
        try #require(signal.signal(for: "a")).observe(values.record)

        signal.send(["a": 2])
        signal.send(["a": nil])

        await values.waitForCount(3)
        #expect(values.snapshot == [1, 2, nil])
        #expect(signal.signal(for: "a") == nil)
    }

    @Test("a state signal says nothing when sent the value it has")
    func atomsDedupe() async {
        let signal = KeepTalkingStateSignal(["a": 1])
        let values = SignalRecorder<[String: Int]>()
        signal.observe(values.record)
        #expect(!signal.send(["a": 1]))
        signal.mutate { $0["a"] = 1 }
        #expect(signal.send(["a": 2]))
        await values.waitForCount(2)
        await values.settle()
        #expect(values.snapshot == [["a": 1], ["a": 2]])
    }
}
