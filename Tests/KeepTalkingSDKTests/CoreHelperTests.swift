import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

struct CoreHelperTests {
    @Test("BoundedMap evicts oldest entries in FIFO order and refreshes updated keys")
    func boundedMapEviction() {
        var map = BoundedMap<String, Int>(capacity: 2)
        map.set(1, forKey: "a")
        map.set(2, forKey: "b")
        // Refresh "a" so "b" becomes oldest.
        map.set(10, forKey: "a")
        map.set(3, forKey: "c")

        #expect(map.count == 2)
        #expect(map["b"] == nil)
        #expect(map["a"] == 10)
        #expect(map["c"] == 3)

        #expect(map.removeValue(forKey: "a") == 10)
        #expect(map.count == 1)
        map.removeAll()
        #expect(map.isEmpty)
    }

    @Test("PathContainment handles root '/', rejects sibling prefixes, and resolves symlinks")
    func pathContainmentChecks() throws {
        #expect(PathContainment.isWithin(path: "/etc/hosts", root: "/"))
        #expect(PathContainment.isWithin(path: "/tmp/work", root: "/tmp/work"))
        #expect(PathContainment.isWithin(path: "/tmp/work/file.txt", root: "/tmp/work"))
        #expect(!PathContainment.isWithin(path: "/tmp/work-secrets/file.txt", root: "/tmp/work"))

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-path-containment-\(UUID().uuidString)", isDirectory: true)
        let allowedDir = tempRoot.appendingPathComponent("allowed", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: allowedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let insideFile = allowedDir.appendingPathComponent("ok.txt")
        let outsideFile = outsideDir.appendingPathComponent("secret.txt")
        let escapeLink = allowedDir.appendingPathComponent("escape")
        try Data("ok".utf8).write(to: insideFile)
        try Data("secret".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)

        #expect(PathContainment.resolvedURL(insideFile, containedIn: [allowedDir]) != nil)
        #expect(PathContainment.resolvedURL(escapeLink, containedIn: [allowedDir]) == nil)
    }

    @Test("ScriptResultBlockParser preserves field order and rejects non-command blocks")
    func scriptResultBlockParser() {
        let nonScript = "stdout: hello\nexit_code: 0"
        #expect(ScriptResultBlockParser.parseFields(nonScript).isEmpty)
        #expect(ScriptResultBlockParser.parseParameters(nonScript).isEmpty)

        let block = """
            command: echo hi
            exit_code: 0
            stdout: hi
            stderr:
            summary: Printed hi
            """
        let fields = ScriptResultBlockParser.parseFields(block)
        #expect(fields.map(\.key) == ["command", "exit_code", "stdout", "stderr", "summary"])
        #expect(fields[0].value == "echo hi")
        #expect(fields[3].value == "<empty>")

        let params = ScriptResultBlockParser.parseParameters(block)
        #expect(params["exit_code"] == "0")
        #expect(params["summary"] == "Printed hi")
    }

    @Test("withDetachedTimeout returns fast values, fails on timeout with late cleanup, and respects cancellation")
    func detachedTimeoutBehavior() async throws {
        struct TimedOut: Error {}

        let fast = try await withDetachedTimeout(.seconds(5), onTimeout: { TimedOut() }) {
            "done"
        }
        #expect(fast == "done")

        let lateCleaned = NIOLockedValueBox<String?>(nil)
        await #expect(throws: TimedOut.self) {
            _ = try await withDetachedTimeout(
                .milliseconds(20),
                cancelOperationOnSettle: false,
                onTimeout: { TimedOut() },
                onLateSuccess: { value in
                    lateCleaned.withLockedValue { $0 = value }
                }
            ) {
                try await Task.sleep(for: .milliseconds(80))
                return "late-value"
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(lateCleaned.withLockedValue { $0 } == "late-value")

        let task = Task {
            try await withDetachedTimeout(.seconds(10), onTimeout: { TimedOut() }) {
                try await Task.sleep(for: .seconds(10))
                return "never"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("Task.valueRespectingCancellation unblocks cancelled waiters without cancelling the shared task")
    func valueRespectingCancellationBehavior() async throws {
        let shared = Task {
            try? await Task.sleep(for: .milliseconds(120))
            return "shared-result"
        }
        let impatient = Task {
            try await shared.valueRespectingCancellation()
        }
        try await Task.sleep(for: .milliseconds(20))
        impatient.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await impatient.value
        }
        #expect(!shared.isCancelled)
        #expect(try await shared.valueRespectingCancellation() == "shared-result")
    }
}
