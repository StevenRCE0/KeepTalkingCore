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
        watch("absent") { _ = signal["z"] }
        watch("b") { _ = signal["b"] }
        signal.send(["c": 9, "b": nil])
        #expect(Set(woken.snapshot.dropFirst(2)) == ["missing", "b", "keys"])
    }

    @Test("an entry's own signal sends its values, then nil when it goes")
    func entriesAreSignals() async {
        let signal = KeepTalkingBatchSignal<String, Int>()
        signal.send(["a": 1])
        let values = SignalRecorder<Int?>()
        signal.signal(for: "a").observe(values.record)

        signal.send(["a": 2])
        signal.send(["a": nil])

        await values.waitForCount(3)
        #expect(values.snapshot == [1, 2, nil])
        #expect(signal["a"] == nil)
        #expect(signal.keys.isEmpty)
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

    @Test("an entry's observer sees the complete batch already in place")
    func observerSeesWholeBatchAtomically() {
        let signal = KeepTalkingBatchSignal<String, Int>()
        signal.send(["a": 1, "b": 2, "c": 3], order: ["a", "b", "c"])

        struct Snapshot: Equatable, Sendable {
            let a: Int?
            let b: Int?
            let c: Int?
            let d: Int?
            let keys: [String]
            let current: [Int]
            let version: Int
        }
        let observed = SignalRecorder<Snapshot>()
        withObservationTracking {
            _ = signal["a"]
        } onChange: {
            observed.record(
                Snapshot(
                    a: signal["a"],
                    b: signal["b"],
                    c: signal["c"],
                    d: signal["d"],
                    keys: signal.keys,
                    current: signal.current,
                    version: signal.version
                )
            )
        }

        signal.send(["a": 10, "b": 20, "c": nil, "d": 40])
        #expect(
            observed.snapshot == [
                Snapshot(a: 10, b: 20, c: nil, d: 40, keys: ["a", "b", "d"], current: [10, 20, 40], version: 2)
            ]
        )
    }
}

extension KeepTalkingBatchSignalTests {
    @Test("a call in one conversation wakes that conversation's readers only")
    func callPresenceIsPerConversation() {
        let presence = KeepTalkingVoiceCallPresenceRegistry()
        let (here, there, me, peer) = (UUID(), UUID(), UUID(), UUID())
        let woken = SignalRecorder<Bool>()
        withObservationTracking {
            _ = presence.hasJoinableCall(in: here, excluding: me)
        } onChange: {
            woken.record(true)
        }

        presence.recordStarted(contextID: there, nodeID: peer)
        presence.recordEnded(contextID: there, nodeID: peer)
        #expect(woken.snapshot.isEmpty)
        #expect(presence.state.keys.isEmpty)

        presence.recordStarted(contextID: here, nodeID: peer)
        #expect(woken.snapshot == [true])
        #expect(presence.hasJoinableCall(in: here, excluding: me))
    }
}
