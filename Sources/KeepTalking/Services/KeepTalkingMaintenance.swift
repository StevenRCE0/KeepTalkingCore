import FluentKit
import Foundation
import NIOConcurrencyHelpers

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum KeepTalkingTransferTempDirectory: Sendable {
    static let rootFolderName = "kt-transfer-temp"
    static let currentRunName = "run-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.lowercased())"
    static let legacyFixedDirectoryNames = ["kt-otb-inbound", "kt-otb-outbox", "kt-staged-files"]

    static func defaultBaseTempURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    }

    static func rootURL(in baseTempURL: URL = defaultBaseTempURL()) -> URL {
        baseTempURL.appendingPathComponent(rootFolderName, isDirectory: true)
    }

    static func currentRunURL(in baseTempURL: URL = defaultBaseTempURL()) -> URL {
        rootURL(in: baseTempURL).appendingPathComponent(currentRunName, isDirectory: true)
    }

    static func subdirectory(_ name: String, in baseTempURL: URL = defaultBaseTempURL()) -> URL {
        currentRunURL(in: baseTempURL).appendingPathComponent(name, isDirectory: true)
    }

    static func processID(fromRunDirectoryName name: String) -> Int32? {
        guard name.hasPrefix("run-") else { return nil }
        let remainder = name.dropFirst("run-".count)
        guard let separator = remainder.firstIndex(of: "-"), separator != remainder.startIndex else {
            return nil
        }
        guard remainder.index(after: separator) != remainder.endIndex else {
            return nil
        }
        guard let pid = Int32(remainder[..<separator]), pid > 0 else {
            return nil
        }
        return pid
    }

    static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if canImport(Darwin) || canImport(Glibc)
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
        #else
        return false
        #endif
    }
}

/// Startup maintenance for an identity and the process's isolated transfer temp directories.
enum KeepTalkingMaintenance: Sendable {
    private static let didPruneTransferTemp = NIOLockedValueBox(false)

    static func runStartup(
        database: any Database,
        threadWorkspaces: KeepTalkingThreadWorkspaceManager
    ) async {
        pruneStaleTransferTempDirsOnce()
        await withDatabaseLane(.background) {
            await KeepTalkingWorkspaceActuator.reapOrphanThreadWorkspaces(of: threadWorkspaces)(database)
        }
    }

    static func pruneStaleTransferTempDirsOnce() {
        let shouldPrune = didPruneTransferTemp.withLockedValue { pruned -> Bool in
            guard !pruned else { return false }
            pruned = true
            return true
        }
        guard shouldPrune else { return }
        pruneStaleTransferTempDirs()
    }

    static func pruneStaleTransferTempDirs(
        in baseTempURL: URL = KeepTalkingTransferTempDirectory.defaultBaseTempURL(),
        currentRunName: String = KeepTalkingTransferTempDirectory.currentRunName,
        isProcessAlive: (Int32) -> Bool = KeepTalkingTransferTempDirectory.isProcessAlive
    ) {
        let fileManager = FileManager()
        let rootURL = KeepTalkingTransferTempDirectory.rootURL(in: baseTempURL)
        if let entries = try? fileManager.contentsOfDirectory(atPath: rootURL.path) {
            for name in entries where name != currentRunName {
                if let pid = KeepTalkingTransferTempDirectory.processID(fromRunDirectoryName: name),
                    isProcessAlive(pid)
                {
                    continue
                }
                try? fileManager.removeItem(at: rootURL.appendingPathComponent(name))
            }
        }
        for legacyName in KeepTalkingTransferTempDirectory.legacyFixedDirectoryNames {
            let legacyURL = baseTempURL.appendingPathComponent(legacyName)
            if fileManager.fileExists(atPath: legacyURL.path) {
                try? fileManager.removeItem(at: legacyURL)
            }
        }
    }
}
