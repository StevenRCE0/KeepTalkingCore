#if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
import Foundation
import NIOConcurrencyHelpers

enum DefaultProcessExecutionSupport {
    static func mergedEnvironment(
        for command: [String],
        environment overrides: [String: String]
    ) -> [String: String] {
        merge(
            shellEnvironment: KeepTalkingLoginShellEnvironment.resolve(),
            command: command,
            overrides: overrides
        )
    }

    static func mergedEnvironmentAsync(
        for command: [String],
        environment overrides: [String: String]
    ) async -> [String: String] {
        let shellEnvironment = await KeepTalkingLoginShellEnvironment.resolveAsync()
        return merge(
            shellEnvironment: shellEnvironment,
            command: command,
            overrides: overrides
        )
    }

    private static func merge(
        shellEnvironment: [String: String],
        command: [String],
        overrides: [String: String]
    ) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // The user's login shell knows where their tools live (Homebrew, nvm,
        // cargo, uv, …); a GUI process launched by launchd does not. Layer it in
        // first so the action's explicit overrides still win.
        environment.merge(shellEnvironment) { _, shell in shell }
        environment.merge(overrides) { _, new in new }
        environment["PATH"] = resolvePathEnvironment(
            command: command,
            environment: environment
        )
        environment["TMPDIR"] = resolveWritableTempDirectory(
            environment: environment
        )
        if environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty ?? true
        {
            environment["HOME"] = NSHomeDirectory()
        }
        return environment
    }

    static func resolveWritableTempDirectory(
        environment: [String: String]
    ) -> String {
        let fileManager = FileManager.default
        let fallback = "/tmp"
        let candidates = [
            environment["TMPDIR"],
            ProcessInfo.processInfo.environment["TMPDIR"],
            NSTemporaryDirectory(),
            fallback,
        ]
        for candidate in candidates {
            guard let candidate else {
                continue
            }
            let path = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else {
                continue
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                isDirectory.boolValue,
                fileManager.isWritableFile(atPath: path)
            else {
                continue
            }
            return path
        }
        return fallback
    }

    static func resolvePathEnvironment(
        command: [String],
        environment: [String: String]
    ) -> String {
        var components = (environment["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let defaults = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        for candidate in defaults where !components.contains(candidate) {
            components.append(candidate)
        }

        if let executable = command.first,
            executable.hasPrefix("/")
        {
            let executableDirectory = URL(fileURLWithPath: executable)
                .deletingLastPathComponent().path
            if !executableDirectory.isEmpty,
                !components.contains(executableDirectory)
            {
                components.insert(executableDirectory, at: 0)
            }
        }

        if components.isEmpty {
            return defaults.joined(separator: ":")
        }
        return components.joined(separator: ":")
    }

    static func readToEnd(_ handle: FileHandle) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try handle.readToEnd() ?? Data()
        }.value
    }

    static func decode(data: Data) -> String {
        String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    private final class UncheckedProcessBox: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    /// Escalates to SIGKILL out-of-band if `process` hasn't exited after `delay`.
    /// Re-checks `isRunning` before killing so a reaped/reused PID is never hit.
    static func scheduleForceKill(_ process: Process, after delay: TimeInterval = 2) {
        let box = UncheckedProcessBox(process)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            let process = box.process
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            if pid > 0 {
                kill(pid, SIGKILL)
            }
        }
    }
}

final class DefaultProcessExitState: Sendable {
    private let status = NIOLockedValueBox<Int32?>(nil)

    func set(status: Int32) {
        self.status.withLockedValue { $0 = status }
    }

    func snapshot() -> Int32? {
        status.withLockedValue { $0 }
    }
}
#endif
