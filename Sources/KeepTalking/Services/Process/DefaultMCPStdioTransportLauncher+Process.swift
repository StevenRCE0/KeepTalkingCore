#if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
import Foundation
import Logging
import MCP
import NIOConcurrencyHelpers

extension DefaultMCPStdioTransportLauncher {
    static var currentLauncher: (any MCPStdioTransportLaunching)? {
        Launcher()
    }

    static func extractMessages(from buffer: inout Data) -> [Data] {
        var messages: [Data] = []
        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let messageData = buffer[..<newlineIndex]
            buffer.removeSubrange(...newlineIndex)
            if !messageData.isEmpty {
                messages.append(Data(messageData))
            }
        }
        if !buffer.isEmpty, isCompleteJSONMessage(buffer) {
            messages.append(buffer)
            buffer.removeAll(keepingCapacity: true)
        }
        return messages
    }

    private static func isCompleteJSONMessage(_ data: Data) -> Bool {
        do {
            _ = try JSONSerialization.jsonObject(with: data)
            return true
        } catch {
            return false
        }
    }
}

private final class DefaultMCPStdioProcessHandler:
    @unchecked Sendable,
    MCPStdioProcessHandling
{
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let exitState: DefaultProcessExitState
    private let terminated = NIOLockedValueBox(false)

    init(
        process: Process,
        stdinPipe: Pipe,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        exitState: DefaultProcessExitState
    ) {
        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.exitState = exitState
    }

    func terminationStatus() -> Int32? {
        exitState.snapshot()
    }

    func terminate() {
        let alreadyTerminated = terminated.withLockedValue { flag -> Bool in
            defer { flag = true }
            return flag
        }
        guard !alreadyTerminated else { return }

        // Non-blocking: send SIGTERM and escalate to SIGKILL out-of-band if the
        // child ignores it. We deliberately do NOT `waitUntilExit()` — terminate
        // runs on the actor / timeout-cleanup path (ACP) and a SIGTERM-ignoring
        // agent would otherwise block it forever, defeating the timeout. Reaping
        // happens via the process's terminationHandler set at launch.
        if process.isRunning {
            process.terminate()
            DefaultProcessExecutionSupport.scheduleForceKill(process)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
    }
}

private struct Launcher: MCPStdioTransportLaunching {
    func launchTransport(
        command: [String],
        environment: [String: String],
        stderrHandler: @escaping @Sendable (Data) -> Void,
        sandboxPolicy: KTSandboxPolicy? = nil
    ) async throws -> MCPStdioTransportHandle {
        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let exitState = DefaultProcessExitState()
        let mergedEnvironment =
            await DefaultProcessExecutionSupport
            .mergedEnvironmentAsync(
                for: command,
                environment: environment
            )

        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.environment = mergedEnvironment
        process.terminationHandler = { process in
            exitState.set(status: process.terminationStatus)
        }

        // Apply sandbox policy before launch.
        if let sandboxPolicy {
            #if os(macOS)
            let sandbox = SeatbeltSandbox()
            try sandbox.apply(policy: sandboxPolicy, to: process)
            #else
            // No OS-level process sandbox backend off macOS (seatbelt is macOS-only),
            // so the MCP subprocess launches UNSANDBOXED on Linux/Windows. A Linux
            // backend (bubblewrap/landlock) can be added via ProcessSandboxing later.
            _ = sandboxPolicy
            #endif
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            do {
                guard let data = try handle.readAvailable(upToCount: 65536) else { return }
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                stderrHandler(data)
            } catch {
                handle.readabilityHandler = nil
            }
        }

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            DefaultMCPStdioProcessHandler(
                process: process,
                stdinPipe: stdinPipe,
                stdoutPipe: stdoutPipe,
                stderrPipe: stderrPipe,
                exitState: exitState
            ).terminate()
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw error
        }

        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let processHandler = DefaultMCPStdioProcessHandler(
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe,
            exitState: exitState
        )

        return MCPStdioTransportHandle(
            transport: MCPPipeTransport(
                inputHandle: stdoutPipe.fileHandleForReading,
                outputHandle: stdinPipe.fileHandleForWriting
            ),
            processHandler: processHandler
        )
    }
}

private actor MCPPipeTransport: Transport {
    private struct ReadState: Sendable {
        var isConnected = false
        var pendingData = Data()
    }

    nonisolated let logger: Logger

    private let inputHandle: FileHandle
    private let outputHandle: FileHandle
    private let readState = NIOLockedValueBox(ReadState())
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    init(
        inputHandle: FileHandle,
        outputHandle: FileHandle,
        logger: Logger? = nil
    ) {
        self.inputHandle = inputHandle
        self.outputHandle = outputHandle
        self.logger =
            logger
            ?? Logger(label: "keepTalking.transport.pipe") { _ in
                SwiftLogNoOpLogHandler()
            }

        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        self.messageStream = stream
        self.messageContinuation = continuation
    }

    func connect() async throws {
        let shouldStart = readState.withLockedValue { state -> Bool in
            guard !state.isConnected else { return false }
            state.isConnected = true
            return true
        }
        guard shouldStart else { return }

        inputHandle.readabilityHandler = { [readState, continuation = messageContinuation] handle in
            let chunk: Data
            do {
                guard let available = try handle.readAvailable(upToCount: 65536) else { return }
                chunk = available
            } catch {
                handle.readabilityHandler = nil
                let shouldFinish = readState.withLockedValue { state -> Bool in
                    guard state.isConnected else { return false }
                    state.isConnected = false
                    state.pendingData.removeAll(keepingCapacity: false)
                    return true
                }
                if shouldFinish {
                    continuation.finish()
                }
                return
            }

            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                let shouldFinish = readState.withLockedValue { state -> Bool in
                    guard state.isConnected else { return false }
                    state.isConnected = false
                    state.pendingData.removeAll(keepingCapacity: false)
                    return true
                }
                if shouldFinish {
                    continuation.finish()
                }
                return
            }

            let messages = readState.withLockedValue { state -> [Data] in
                guard state.isConnected else { return [] }
                state.pendingData.append(chunk)
                return DefaultMCPStdioTransportLauncher.extractMessages(from: &state.pendingData)
            }
            for message in messages {
                continuation.yield(message)
            }
        }
    }

    func disconnect() async {
        let shouldFinish = readState.withLockedValue { state -> Bool in
            guard state.isConnected else { return false }
            state.isConnected = false
            state.pendingData.removeAll(keepingCapacity: false)
            return true
        }
        guard shouldFinish else { return }
        inputHandle.readabilityHandler = nil
        messageContinuation.finish()
    }

    func send(_ data: Data) async throws {
        let isConnected = readState.withLockedValue { $0.isConnected }
        guard isConnected else {
            throw MCPError.internalError("Pipe transport is not connected")
        }

        var payload = data
        payload.append(UInt8(ascii: "\n"))
        try outputHandle.write(contentsOf: payload)
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        messageStream
    }
}
#endif
