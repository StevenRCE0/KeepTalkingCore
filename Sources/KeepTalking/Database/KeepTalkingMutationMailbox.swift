import Dispatch
import Foundation
import NIOConcurrencyHelpers

/// Who a store is among those open on the same database file, in this process or in others.
public enum KeepTalkingStoreRole: Sendable {
    /// The one whose signals are followed. It takes in what guests write.
    case owner
    /// Opened for a moment beside the owner, as an extension does. It tells the owner which rows it wrote.
    case guest
}

/// Carries the rows guests wrote to the owner, as files in a folder beside the database. They wait there while the
/// owner is suspended or not running.
final class KeepTalkingMutationMailbox: Sendable {
    static let suffix = "-mutations"

    /// Dispatch sources can be used from any thread, but aren't marked Sendable.
    private struct Watch: @unchecked Sendable {
        let source: any DispatchSourceProtocol
    }

    private let folder: URL
    private let taking = NIOLock()
    private let watch = NIOLockedValueBox<Watch?>(nil)

    init(besides databaseURL: URL) {
        folder = URL(filePath: databaseURL.path + Self.suffix, directoryHint: .isDirectory)
    }

    deinit {
        watch.withLockedValue { $0?.source.cancel() }
    }

    func post(_ changes: KeepTalkingRowChanges) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(changes)
            .write(to: folder.appending(path: "\(UUID().uuidString).json"), options: .atomic)
    }

    /// Hands over what has been posted. Returns once everything posted before the call has been handed over, whoever
    /// did it.
    func take(_ register: (KeepTalkingRowChanges) -> Void) {
        taking.withLock {
            let posted =
                (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in posted where file.pathExtension == "json" {
                // One that can't be read still says that something was written.
                let changes = (try? Data(contentsOf: file))
                    .flatMap { try? JSONDecoder().decode(KeepTalkingRowChanges.self, from: $0) }
                register(changes ?? .everything)
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func onPost(_ handle: @escaping @Sendable () -> Void) throws {
        #if canImport(Darwin)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .global(qos: .userInitiated))
        source.setEventHandler(handler: handle)
        source.setCancelHandler { close(descriptor) }
        watch.withLockedValue { watch in
            watch?.source.cancel()
            watch = Watch(source: source)
        }
        source.resume()
        #endif
    }
}
