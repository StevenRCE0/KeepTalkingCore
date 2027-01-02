import Foundation
import Testing

@testable import KeepTalkingSDK

struct KeepTalkingMaintenanceTests {
    private func makeBaseTempDirectory() throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("kt-transfer-temp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    @Test("subdirectory nests under kt-transfer-temp/<currentRunName>/<name>")
    func subdirectoryNesting() throws {
        let base = try makeBaseTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let url = KeepTalkingTransferTempDirectory.subdirectory("kt-otb-outbox", in: base)
        let expected =
            base
            .appendingPathComponent(KeepTalkingTransferTempDirectory.rootFolderName, isDirectory: true)
            .appendingPathComponent(KeepTalkingTransferTempDirectory.currentRunName, isDirectory: true)
            .appendingPathComponent("kt-otb-outbox", isDirectory: true)

        #expect(url == expected)
    }

    @Test("processID parses valid run directory names and rejects invalid ones")
    func processIDParsing() {
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run-42-abcd") == 42)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run-12345-a-b-c") == 12345)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run-0-abcd") == nil)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run--5-abcd") == nil)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run-abc-def") == nil)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run-42-") == nil)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "run-42") == nil)
        #expect(KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: "other-42-abcd") == nil)
    }

    @Test("prune cleans dead and malformed run dirs and legacy roots while preserving active and unrelated dirs")
    func pruneBehavior() throws {
        let base = try makeBaseTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default

        let root = KeepTalkingTransferTempDirectory.rootURL(in: base)
        let currentRun = "run-100-current"
        let aliveRun = "run-200-alive"
        let deadRun = "run-300-dead"
        let malformedRun = "leftover-dir"
        for name in [currentRun, aliveRun, deadRun, malformedRun] {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }

        for legacy in KeepTalkingTransferTempDirectory.legacyFixedDirectoryNames {
            try fm.createDirectory(at: base.appendingPathComponent(legacy), withIntermediateDirectories: true)
        }
        let unrelatedDir = base.appendingPathComponent("unrelated-dir")
        let unrelatedFile = base.appendingPathComponent("unrelated.txt")
        try fm.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: unrelatedFile)

        KeepTalkingMaintenance.pruneStaleTransferTempDirs(
            in: base,
            currentRunName: currentRun,
            isProcessAlive: { $0 == 200 }
        )

        #expect(fm.fileExists(atPath: root.appendingPathComponent(currentRun).path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent(aliveRun).path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(deadRun).path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(malformedRun).path))
        for legacy in KeepTalkingTransferTempDirectory.legacyFixedDirectoryNames {
            #expect(!fm.fileExists(atPath: base.appendingPathComponent(legacy).path))
        }
        #expect(fm.fileExists(atPath: unrelatedDir.path))
        #expect(fm.fileExists(atPath: unrelatedFile.path))
    }

    @Test("prune is a no-op when kt-transfer-temp does not exist")
    func pruneWithoutRoot() throws {
        let base = try makeBaseTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let unrelated = base.appendingPathComponent("unrelated-sibling")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)

        KeepTalkingMaintenance.pruneStaleTransferTempDirs(
            in: base,
            currentRunName: "run-100-current",
            isProcessAlive: { _ in false }
        )

        #expect(fm.fileExists(atPath: unrelated.path))
        #expect(!fm.fileExists(atPath: KeepTalkingTransferTempDirectory.rootURL(in: base).path))
    }
}
