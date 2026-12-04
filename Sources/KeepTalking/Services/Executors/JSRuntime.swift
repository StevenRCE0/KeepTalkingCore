import Foundation

/// Runtime that evaluates a JavaScript source string and returns the value of
/// the last expression together with anything written to `console.*`.
///
/// The SDK is platform-neutral, so the actual JS engine (JavaScriptCore on
/// Apple platforms, QuickJS / duktape / etc. elsewhere) is supplied by the
/// host via `KeepTalkingClient.setJSRuntime`. No JS-engine imports leak into
/// the SDK target — Linux server peers stay buildable as long as they ship
/// (or omit) their own runtime conformance.
///
/// V1 is intentionally local-only: no `fetch`, no host bridge to KT data,
/// no action invocation. The protocol shape leaves room for a future
/// host-bridge parameter without breaking call sites.
public protocol KeepTalkingJSRuntime: Sendable {
    func evaluate(
        _ source: String,
        options: KeepTalkingJSEvaluationOptions
    ) async throws -> KeepTalkingJSEvaluationResult
}

public struct KeepTalkingJSEvaluationOptions: Sendable {
    public var timeoutMilliseconds: Int
    public var maxOutputBytes: Int

    public init(
        timeoutMilliseconds: Int = 5_000,
        maxOutputBytes: Int = 16_384
    ) {
        self.timeoutMilliseconds = timeoutMilliseconds
        self.maxOutputBytes = maxOutputBytes
    }
}

public struct KeepTalkingJSEvaluationResult: Sendable {
    public let value: String
    public let consoleOutput: String
    public let isError: Bool
    public let errorMessage: String?
    public let truncated: Bool

    public init(
        value: String,
        consoleOutput: String,
        isError: Bool,
        errorMessage: String? = nil,
        truncated: Bool = false
    ) {
        self.value = value
        self.consoleOutput = consoleOutput
        self.isError = isError
        self.errorMessage = errorMessage
        self.truncated = truncated
    }
}

public enum KeepTalkingJSRuntimeError: LocalizedError {
    case runtimeNotConfigured

    public var errorDescription: String? {
        switch self {
            case .runtimeNotConfigured:
                return "No JavaScript runtime is configured on this client."
        }
    }
}
