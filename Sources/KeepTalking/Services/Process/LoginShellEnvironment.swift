// Gated to platforms where Foundation's `Process` exists (macOS/Linux/Windows),
// like the rest of the process layer. iOS-family builds never spawn anything.
#if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
import Foundation
import Logging
import NIOConcurrencyHelpers

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The environment the user's **login shell** exports — resolved once per process
/// and layered under every subprocess the SDK spawns (stdio MCP servers, ACP
/// agents, skill scripts and probes).
///
/// A GUI app launched from Finder or the Dock inherits launchd's minimal
/// environment: `PATH` is `/usr/bin:/bin:/usr/sbin:/sbin` and nothing from the
/// user's shell profile is visible — not Homebrew, not nvm/fnm/volta, cargo,
/// pipx/uv, Go, `~/.local/bin`, nor variables like `NVM_DIR` or `JAVA_HOME`.
/// Hard-coding a few directories cannot keep up with version managers, so this
/// does what editors settled on (VS Code's `resolveShellEnv`, Zed's
/// `shell_env`): run the login shell interactively (`$SHELL -i -l -c`), have it
/// print its environment between two markers, and capture that. Interactive
/// matters because `nvm`-style initialisation typically lives in `.zshrc`,
/// which only interactive shells read.
///
/// Resolution is lazy, cached for the lifetime of the process, serialised so
/// concurrent first callers spawn one shell, and bounded by ``timeout``. On any
/// failure it resolves to an empty set, which leaves the process environment
/// (plus `DefaultProcessExecutionSupport`'s PATH defaults) in effect — never
/// worse than before.
public enum KeepTalkingLoginShellEnvironment {
    public static let resolvingMarkerVariable = "KEEPTALKING_RESOLVING_ENVIRONMENT"

    public static let timeout: TimeInterval = 10

    static let excludedVariables: Set<String> = [
        "SHLVL", "PWD", "OLDPWD", "_", resolvingMarkerVariable,
    ]

    private static let cache = Cache()
    private static let logger = Logger(label: "keepTalking.process.loginShellEnvironment")

    /// The login shell's exported variables (minus `excludedVariables`), or an
    /// empty dictionary when they could not be resolved. Blocks the first caller
    /// for the duration of one shell start-up; later calls return the cache.
    public static func resolve() -> [String: String] {
        cache.value(orResolve: { resolveNow() })
    }

    /// Suspends without blocking Swift's cooperative pool until the login
    /// shell environment has been resolved (or returns immediately from cache).
    public static func resolveAsync() async -> [String: String] {
        await cache.valueAsync(orResolve: { resolveNow() })
    }

    /// Starts resolution on a background queue so the first spawn doesn't pay
    /// for it. Call once at app launch (the app delegate does).
    public static func prewarm() {
        cache.prewarm(orResolve: { resolveNow() })
    }

    /// Drops the cached result so the next ``resolve()`` runs the shell again —
    /// after the user edits their profile, for instance.
    public static func invalidate() {
        cache.reset()
    }

    // MARK: - Resolution

    static func resolveNow(timeout: TimeInterval = timeout) -> [String: String] {
        let processEnvironment = ProcessInfo.processInfo.environment
        // A profile that itself launches something SDK-backed would otherwise
        // recurse: the nested process sees the marker and stops here.
        guard processEnvironment[resolvingMarkerVariable] == nil else {
            return [:]
        }
        guard let shell = loginShellPath(environment: processEnvironment) else {
            logger.warning("No usable login shell found; subprocesses keep the process environment.")
            return [:]
        }

        let marker = "__KT_LOGIN_ENV_\(UUID().uuidString)__"
        let started = Date()
        do {
            let output = try capture(
                shell: shell, marker: marker, environment: processEnvironment, timeout: timeout)
            let variables = parse(output, marker: marker)
            if variables.isEmpty {
                logger.warning(
                    "Login shell \(shell) printed no environment; subprocesses keep the process environment."
                )
            } else {
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                logger.info(
                    "Resolved \(variables.count) variables from login shell \(shell) in \(elapsed)ms."
                )
            }
            return variables
        } catch {
            logger.warning(
                "Login shell \(shell) environment resolution failed: \(error.localizedDescription)"
            )
            return [:]
        }
    }

    /// The user's login shell: `$SHELL`, then the account's shell from the
    /// passwd database, then platform defaults — the first that exists and is
    /// not a `nologin`/`false` placeholder.
    static func loginShellPath(environment: [String: String]) -> String? {
        var candidates: [String] = []
        if let shell = environment["SHELL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !shell.isEmpty
        {
            candidates.append(shell)
        }
        if let shell = passwdShell(uid: getuid()) {
            candidates.append(shell)
        }
        #if os(macOS)
        candidates.append("/bin/zsh")
        #endif
        candidates.append(contentsOf: ["/bin/bash", "/usr/bin/bash", "/bin/sh"])

        let fileManager = FileManager.default
        return candidates.first { candidate in
            let name = URL(fileURLWithPath: candidate).lastPathComponent
            guard name != "nologin", name != "false" else { return false }
            return fileManager.isExecutableFile(atPath: candidate)
        }
    }

    static func passwdShell(uid: uid_t) -> String? {
        let sysconfSize = sysconf(_SC_GETPW_R_SIZE_MAX)
        var bufferSize = sysconfSize > 0 ? Int(sysconfSize) : 1024
        let maxBufferSize = 64 * 1024

        while bufferSize <= maxBufferSize {
            var pwd = passwd()
            var result: UnsafeMutablePointer<passwd>?
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let status = buffer.withUnsafeMutableBufferPointer { buf in
                getpwuid_r(uid, &pwd, buf.baseAddress, buf.count, &result)
            }
            if status == 0 {
                guard let entry = result, let shell = entry.pointee.pw_shell else { return nil }
                return String(cString: shell)
            }
            guard status == ERANGE else { return nil }
            bufferSize *= 2
        }
        return nil
    }

    enum ResolutionError: Error, LocalizedError {
        case timedOut(TimeInterval)
        case exited(Int32)

        var errorDescription: String? {
            switch self {
                case .timedOut(let seconds):
                    return "the shell did not finish within \(Int(seconds))s"
                case .exited(let status):
                    return "the shell exited with status \(status)"
            }
        }
    }

    /// Runs `shell -i -l -c '<print env between markers>'` and returns its
    /// stdout. Output goes to a temp file rather than a pipe: a profile that
    /// starts a background daemon (ssh-agent, gpg-agent) would keep a pipe's
    /// write end open long after the shell exits and hang a read-to-end.
    static func capture(
        shell: String,
        marker: String,
        environment: [String: String],
        timeout: TimeInterval = timeout
    ) throws -> Data {
        let script =
            "printf '%s' '\(marker)'; /usr/bin/env -0 || env -0; printf '%s' '\(marker)'"

        let fileManager = FileManager.default
        let outputURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("kt-login-env-\(UUID().uuidString.lowercased())")
        let fd = outputURL.path.withCString { path in
            open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { try? fileManager.removeItem(at: outputURL) }

        var shellEnvironment = environment
        shellEnvironment[resolvingMarkerVariable] = "1"

        let terminationStatus: Int32
        #if canImport(Darwin)
        terminationStatus = try runDetachedDarwinShell(
            shell: shell,
            script: script,
            environment: shellEnvironment,
            outputFD: fd,
            timeout: timeout
        )
        #else
        let outputHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Separate flags rather than `-ilc`: every POSIX shell and fish accept them.
        process.arguments = ["-i", "-l", "-c", script]
        process.environment = shellEnvironment
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            try? outputHandle.close()
            throw error
        }
        // The child holds its own descriptor; release ours.
        try? outputHandle.close()

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            // Our own helper shell: nothing to lose by killing it outright.
            if process.isRunning {
                let pid = process.processIdentifier
                if pid > 0 { kill(pid, SIGKILL) }
            }
            _ = finished.wait(timeout: .now() + 1)
            throw ResolutionError.timedOut(timeout)
        }
        terminationStatus = process.terminationStatus
        #endif

        let data = try Data(contentsOf: outputURL)
        // A non-zero status with a complete dump is still usable (a noisy
        // profile may end with a failing command); only an empty dump is fatal.
        if data.isEmpty, terminationStatus != 0 {
            throw ResolutionError.exited(terminationStatus)
        }

        return data
    }

    #if canImport(Darwin)
    /// Spawns `shell -i -l -c` in a new session (`POSIX_SPAWN_SETSID`) so an
    /// interactive shell does not stop on `/dev/tty` `SIGTTIN`/`SIGTTOU` when
    /// the host process runs inside a controlling terminal.
    private static func runDetachedDarwinShell(
        shell: String,
        script: String,
        environment: [String: String],
        outputFD: Int32,
        timeout: TimeInterval
    ) throws -> Int32 {
        var parentOwnsFD = true
        defer {
            if parentOwnsFD {
                _ = close(outputFD)
            }
        }

        var fileActions: posix_spawn_file_actions_t?
        let actionsInit = posix_spawn_file_actions_init(&fileActions)
        guard actionsInit == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: actionsInit) ?? .EIO)
        }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        var attr: posix_spawnattr_t?
        let attrInit = posix_spawnattr_init(&attr)
        guard attrInit == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: attrInit) ?? .EIO)
        }
        defer { _ = posix_spawnattr_destroy(&attr) }

        for status in [
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_adddup2(&fileActions, outputFD, STDOUT_FILENO),
            posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0),
            posix_spawn_file_actions_addchdir_np(&fileActions, NSHomeDirectory()),
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)),
        ] where status != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO)
        }

        let arguments = [shell, "-i", "-l", "-c", script]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer {
            for ptr in argv where ptr != nil { free(ptr) }
        }

        let envEntries = environment.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envEntries.map { strdup($0) }
        envp.append(nil)
        defer {
            for ptr in envp where ptr != nil { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, shell, &fileActions, &attr, &argv, &envp)
        parentOwnsFD = false
        _ = close(outputFD)

        guard spawnStatus == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: spawnStatus) ?? .EIO)
        }

        let spawnedPID = pid
        let statusBox = NIOLockedValueBox<Int32>(0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async { [spawnedPID] in
            var status: Int32 = 0
            while waitpid(spawnedPID, &status, 0) == -1 && errno == EINTR {}
            statusBox.withLockedValue { $0 = status }
            finished.signal()
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            if spawnedPID > 0 {
                kill(-spawnedPID, SIGKILL)
                kill(spawnedPID, SIGKILL)
            }
            _ = finished.wait(timeout: .now() + 1)
            throw ResolutionError.timedOut(timeout)
        }

        let rawStatus = statusBox.withLockedValue { $0 }

        return (rawStatus & 0x7f) == 0
            ? (rawStatus >> 8) & 0xff
            : 128 + (rawStatus & 0x7f)
    }
    #endif

    /// Extracts `KEY=VALUE` entries from the NUL-separated dump between the two
    /// markers. Anything outside the markers (profile chatter) is ignored, as
    /// are entries without a key and the `excludedVariables`.
    static func parse(_ data: Data, marker: String) -> [String: String] {
        guard let markerData = marker.data(using: .utf8),
            let first = data.range(of: markerData),
            let last = data.range(of: markerData, options: .backwards),
            first.upperBound <= last.lowerBound
        else {
            return [:]
        }

        var variables: [String: String] = [:]
        for entry in data[first.upperBound..<last.lowerBound].split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let separator = text.firstIndex(of: "="), separator != text.startIndex else {
                continue
            }
            let key = String(text[..<separator])
            guard !excludedVariables.contains(key) else { continue }
            variables[key] = String(text[text.index(after: separator)...])
        }
        return variables
    }

    /// Serialises resolution across both synchronous and async callers so
    /// concurrent first callers spawn a single login shell without stalling
    /// Swift's cooperative pool inside `DispatchQueue.sync`.
    private final class Cache: Sendable {
        private struct State: Sendable {
            var stored: [String: String]?
            var isResolving = false
            var generation: UInt64 = 0
            var asyncWaiters: [CheckedContinuation<[String: String], Never>] = []
            var syncWaiters: [DispatchSemaphore] = []
        }

        private let state = NIOLockedValueBox(State())
        private let workerQueue = DispatchQueue(
            label: "keepTalking.process.loginShellEnvironment.worker",
            qos: .utility,
            attributes: .concurrent
        )

        func value(orResolve resolve: @escaping @Sendable () -> [String: String]) -> [String: String] {
            let semaphore = DispatchSemaphore(value: 0)
            enum Decision {
                case cached([String: String])
                case wait(DispatchSemaphore)
            }
            var resolveGeneration: UInt64?

            let decision = state.withLockedValue { state -> Decision in
                if let stored = state.stored {
                    return .cached(stored)
                }
                state.syncWaiters.append(semaphore)
                if !state.isResolving {
                    state.isResolving = true
                    resolveGeneration = state.generation
                }
                return .wait(semaphore)
            }

            if let resolveGeneration {
                scheduleResolve(generation: resolveGeneration, resolve: resolve)
            }

            switch decision {
                case .cached(let cached):
                    return cached
                case .wait(let sem):
                    sem.wait()
                    return state.withLockedValue { $0.stored } ?? [:]
            }
        }

        func valueAsync(orResolve resolve: @escaping @Sendable () -> [String: String]) async -> [String: String] {
            if let cached = state.withLockedValue({ $0.stored }) {
                return cached
            }
            return await withCheckedContinuation { continuation in
                var resolveGeneration: UInt64?
                let immediate = state.withLockedValue { state -> [String: String]? in
                    if let stored = state.stored {
                        return stored
                    }
                    state.asyncWaiters.append(continuation)
                    if !state.isResolving {
                        state.isResolving = true
                        resolveGeneration = state.generation
                    }
                    return nil
                }
                if let resolveGeneration {
                    scheduleResolve(generation: resolveGeneration, resolve: resolve)
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        }

        func prewarm(orResolve resolve: @escaping @Sendable () -> [String: String]) {
            let resolveGeneration = state.withLockedValue { state -> UInt64? in
                guard state.stored == nil, !state.isResolving else { return nil }
                state.isResolving = true
                return state.generation
            }
            if let resolveGeneration {
                scheduleResolve(generation: resolveGeneration, resolve: resolve)
            }
        }

        func reset() {
            let waiters = state.withLockedValue {
                state -> ([CheckedContinuation<[String: String], Never>], [DispatchSemaphore]) in
                state.stored = nil
                state.isResolving = false
                state.generation &+= 1
                let asyncList = state.asyncWaiters
                let syncList = state.syncWaiters
                state.asyncWaiters.removeAll()
                state.syncWaiters.removeAll()
                return (asyncList, syncList)
            }
            for continuation in waiters.0 {
                continuation.resume(returning: [:])
            }
            for sem in waiters.1 {
                sem.signal()
            }
        }

        private func scheduleResolve(
            generation: UInt64,
            resolve: @escaping @Sendable () -> [String: String]
        ) {
            workerQueue.async { [self] in
                let resolved = resolve()
                let delivery = state.withLockedValue {
                    state
                        -> (
                            [String: String],
                            [CheckedContinuation<[String: String], Never>],
                            [DispatchSemaphore]
                        )? in
                    // Ignore results from a generation already superseded by `invalidate()`.
                    guard state.generation == generation else { return nil }
                    state.stored = resolved
                    state.isResolving = false
                    let asyncList = state.asyncWaiters
                    let syncList = state.syncWaiters
                    state.asyncWaiters.removeAll()
                    state.syncWaiters.removeAll()
                    return (resolved, asyncList, syncList)
                }
                guard let (resultToDeliver, asyncList, syncList) = delivery else { return }
                for continuation in asyncList {
                    continuation.resume(returning: resultToDeliver)
                }
                for sem in syncList {
                    sem.signal()
                }
            }
        }
    }
}
#endif
