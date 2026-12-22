import Foundation
import MCP
import Testing

@testable import KeepTalkingSDK

struct FilesystemActionManagerTests {
    @Test("sed replaces multiline text with structured arguments")
    func multilineSed() async throws {
        let fixture = try Fixture(content: "before\nstart\nmiddle\nend\nafter\n")
        defer { fixture.remove() }

        _ = try await fixture.callSed([
            "pattern": .string("start.*end"),
            "replacement": .string("new\nblock"),
            "flags": .string("s"),
        ])

        #expect(try String(contentsOf: fixture.file, encoding: .utf8) == "before\nnew\nblock\nafter\n")
    }

    @Test("grep skips hidden directories and node_modules")
    func grepSkipsHiddenAndDependencies() async throws {
        let fixture = try Fixture(content: "needle visible\n")
        defer { fixture.remove() }
        try fixture.write("needle hidden\n", to: ".vercel/output/page.html")
        try fixture.write("needle dependency\n", to: "node_modules/pkg/index.js")

        let output = try await fixture.text(.grep, ["pattern": .string("needle"), "path": .string(".")])

        #expect(output.contains("needle visible"))
        #expect(!output.contains("hidden"))
        #expect(!output.contains("dependency"))

        let inside = try await fixture.text(.grep, ["pattern": .string("needle"), "path": .string(".vercel")])
        #expect(inside.contains("needle hidden"))
    }

    @Test("grep clips long lines around the match")
    func grepClipsLongLines() async throws {
        let longLine = String(repeating: "a", count: 50_000) + "needle" + String(repeating: "b", count: 50_000)
        let fixture = try Fixture(content: longLine + "\nneedle short\n")
        defer { fixture.remove() }

        let output = try await fixture.text(.grep, ["pattern": .string("needle"), "path": .string(".")])
        let lines = output.split(separator: "\n")

        #expect(lines.count == 2)
        #expect(lines.allSatisfy { $0.contains("needle") && $0.count < 600 })
    }

    @Test("grep aborts once its output passes what an envelope may carry")
    func grepAbortsWhenTooLarge() async throws {
        let fixture = try Fixture(content: Array(repeating: "needle", count: 40_000).joined(separator: "\n"))
        defer { fixture.remove() }

        await #expect(throws: FilesystemActionManagerError.self) {
            try await fixture.text(.grep, ["pattern": .string("needle"), "path": .string(".")])
        }
    }

    @Test("read-file refuses files bigger than an envelope may carry")
    func readFileAbortsOnLargeFile() async throws {
        let fixture = try Fixture(content: String(repeating: "x", count: ToolOutputBudget.envelopeBytes + 1))
        defer { fixture.remove() }
        try fixture.write("small", to: "small.txt")

        #expect(try await fixture.text(.readFile, ["path": .string("small.txt")]) == "small")
        await #expect(throws: FilesystemActionManagerError.self) {
            try await fixture.text(.readFile, ["path": .string("fixture.txt")])
        }
    }

    @Test("action results are clipped to the text budget")
    func actionResultBudget() {
        let content: [Tool.Content] = [
            .text(text: String(repeating: "x", count: 100), annotations: nil, _meta: nil),
            .text(text: String(repeating: "y", count: 100), annotations: nil, _meta: nil),
            .text(text: "dropped", annotations: nil, _meta: nil),
        ]

        let clipped = content.clippedText(toUTF8Bytes: 150)

        #expect(clipped.count == 2)
        guard case .text(let second, _, _) = clipped[1] else {
            Issue.record("expected text")
            return
        }
        #expect(second.hasPrefix(String(repeating: "y", count: 50) + "\n…[output truncated"))
    }
}

private struct Fixture {
    let root: URL
    let file: URL
    let action: KeepTalkingAction

    init(content: String) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("filesystem-action-\(UUID())", isDirectory: true)
        file = root.appendingPathComponent("fixture.txt")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        try content.write(to: file, atomically: true, encoding: .utf8)
        action = KeepTalkingAction(
            payload: .filesystem(KeepTalkingFilesystemBundle(rootPath: root.path)),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
    }

    func callSed(_ arguments: [String: Value]) async throws -> [Tool.Content] {
        var arguments = arguments
        arguments["operation"] = .string(KeepTalkingFilesystemOperation.sed.rawValue)
        arguments["path"] = .string(file.lastPathComponent)
        return try await FilesystemActionManager().callAction(
            action: action,
            call: KeepTalkingActionCall(
                action: try #require(action.id),
                arguments: arguments
            ),
            scope: .all,
            contextID: UUID(),
            callerNodeID: UUID(),
            isLocalExecution: true
        ).content
    }

    func write(_ content: String, to relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    func text(
        _ operation: KeepTalkingFilesystemOperation, _ arguments: [String: Value]
    ) async throws -> String {
        var arguments = arguments
        arguments["operation"] = .string(operation.rawValue)
        let content = try await FilesystemActionManager().callAction(
            action: action,
            call: KeepTalkingActionCall(action: try #require(action.id), arguments: arguments),
            scope: .all,
            contextID: UUID(),
            callerNodeID: UUID(),
            isLocalExecution: true
        ).content
        return content.compactMap {
            if case .text(let text, _, _) = $0 { return text }
            return nil
        }.joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
