// The workspace harvest lives in the macOS half of the IO manager.
#if os(macOS)
import Foundation
import Testing

@testable import KeepTalkingSDK

/// A thread workspace outlives its runs. A run's harvest delivers the files
/// THAT run wrote — never one an earlier run left behind, which used to be
/// re-delivered by every later run and credited to the wrong action.
struct WorkspaceHarvestTests {

    @Test("harvest delivers only files written or rewritten since the run started")
    func harvestSkipsEarlierRunsLeftovers() throws {
        let workspace = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kt-harvest-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: workspace.appendingPathComponent(name))
        }
        let slots: Set<String> = [workspace.appendingPathComponent("result").standardizedFileURL.path]
        func harvested(since baseline: [String: KeepTalkingIOManager.WorkspaceFileStamp]) -> [String] {
            KeepTalkingIOManager.harvestCandidates(
                in: workspace, declaredSlotPaths: slots, baseline: baseline
            ).map(\.lastPathComponent)
        }

        // First run: everything it wrote outside its slot is its output.
        let first = KeepTalkingIOManager.workspaceFileStamps(in: workspace)
        try write("list_windows.swift", "print(1)")
        try write("notes.txt", "a")
        try write("result", "slot")
        #expect(harvested(since: first) == ["list_windows.swift", "notes.txt"])

        // Second run: the untouched leftover stays out; a rewrite and a new file are in.
        let second = KeepTalkingIOManager.workspaceFileStamps(in: workspace)
        try write("notes.txt", "ab")
        try write("shot.png", "png")
        #expect(harvested(since: second) == ["notes.txt", "shot.png"])

        // A run that writes nothing harvests nothing.
        let third = KeepTalkingIOManager.workspaceFileStamps(in: workspace)
        #expect(harvested(since: third).isEmpty)
    }

    @Test("KeepTalkingThreadWorkspaceManager enforces quota and protects discardRunDirectory")
    func workspaceManagerQuotaAndDiscardContainment() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-ws-mgr-\(UUID().uuidString)", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let baseDir = tempRoot.appendingPathComponent("workspaces", isDirectory: true)
        let manager = KeepTalkingThreadWorkspaceManager(baseDirectory: baseDir, perThreadByteQuota: 16)
        let threadID = UUID()

        #expect(await manager.isUnderQuota(threadID: threadID))

        let wsDir = try await manager.workspace(for: threadID)
        try Data(repeating: 1, count: 8).write(to: wsDir.appendingPathComponent("small.bin"))
        #expect(await manager.isUnderQuota(threadID: threadID))

        try Data(repeating: 2, count: 64).write(to: wsDir.appendingPathComponent("big.bin"))
        #expect(!(await manager.isUnderQuota(threadID: threadID)))

        let runDir = try await manager.makeRunDirectory()
        await manager.discardRunDirectory(outsideDir)
        #expect(FileManager.default.fileExists(atPath: outsideDir.path))

        let runsDir = runDir.deletingLastPathComponent()
        await manager.discardRunDirectory(runsDir)
        #expect(FileManager.default.fileExists(atPath: runDir.path))

        await manager.discardRunDirectory(runDir)
        #expect(!FileManager.default.fileExists(atPath: runDir.path))
    }
}
#endif
