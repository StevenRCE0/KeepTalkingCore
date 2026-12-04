#if os(macOS)
import Foundation
import Testing

@testable import KeepTalkingSDK

/// Proves the Workstream-1 unification: a grant scope narrows the COMPILED
/// sandbox policy, not just the in-process call gate. Assertions are scoped to
/// the action's own root path because `SeatbeltSandbox` baseline rules always
/// emit `file-read*`/`file-write*` for the temp directory.
struct ScopeResolverScopeTests {
    private let root = "/tmp/kt-scope-test-root"
    private var readRuleForRoot: String { "file-read* (subpath \"\(root)\"" }
    private var writeRuleForRoot: String { "file-write* (subpath \"\(root)\"" }

    private func filesystemAction() -> KeepTalkingAction {
        let action = KeepTalkingAction(
            payload: .filesystem(KeepTalkingFilesystemBundle(rootPath: root)),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
        // `descriptor` is a Fluent `@Field` (not `@OptionalField`): reading it
        // before it's set traps. A real action is always DB-fetched or has its
        // descriptor assigned; initialize it to nil here so `resolvedDescriptor`
        // falls through to the implicit filesystem descriptor.
        action.descriptor = nil
        return action
    }

    private func profile(callerScope: KeepTalkingActionScope) throws -> String {
        let policy = try ScopeResolver.resolvedPolicy(
            for: filesystemAction(),
            callerScope: callerScope,
            sandbox: SeatbeltSandbox()
        )
        return String(decoding: policy.platformPayload, as: UTF8.self)
    }

    @Test("read-only grant → root is readable but NOT writable in the seatbelt profile")
    func readOnlyGrantNarrowsSandbox() throws {
        let profile = try profile(callerScope: .verbs([.read, .ls, .grep]))
        #expect(profile.contains(readRuleForRoot))
        #expect(!profile.contains(writeRuleForRoot))
    }

    @Test("write grant → root is writable in the seatbelt profile")
    func writeGrantAllowsWrite() throws {
        let profile = try profile(callerScope: .verbs([.read, .ls, .grep, .write]))
        #expect(profile.contains(writeRuleForRoot))
    }

    @Test("`.all` grant → full filesystem capability (root readable AND writable)")
    func allScopeKeepsFullCapability() throws {
        let profile = try profile(callerScope: .all)
        #expect(profile.contains(readRuleForRoot))
        #expect(profile.contains(writeRuleForRoot))
    }

    @Test("SeatbeltSandbox.apply throws invalidProfile on empty or invalid UTF-8 payload")
    func seatbeltThrowsOnInvalidProfile() throws {
        let sandbox = SeatbeltSandbox()
        let descriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(description: "Run", verbs: [.read]),
            directories: ["work": URL(fileURLWithPath: "/tmp")]
        )

        let emptyPolicy = KTSandboxPolicy(descriptor: descriptor, platformPayload: Data())
        #expect(throws: SeatbeltSandboxError.invalidProfile) {
            try sandbox.apply(policy: emptyPolicy, to: Process())
        }

        let invalidUTF8Policy = KTSandboxPolicy(
            descriptor: descriptor,
            platformPayload: Data([0xFF, 0xFE, 0xFD])
        )
        #expect(throws: SeatbeltSandboxError.invalidProfile) {
            try sandbox.apply(policy: invalidUTF8Policy, to: Process())
        }
    }

    @Test("SeatbeltSandbox compiles without bare mach-lookup and canonicalizes /tmp")
    func seatbeltScopesMachLookupAndCanonicalizesPaths() throws {
        let sandbox = SeatbeltSandbox()
        let toolURL = URL(fileURLWithPath: "/tmp/kt-seatbelt-cmd-\(UUID().uuidString)")
        try Data("#!/bin/sh\n".utf8).write(to: toolURL)
        defer { try? FileManager.default.removeItem(at: toolURL) }

        let readOnlyDescriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(description: "Read", verbs: [.read, .execute]),
            object: KeepTalkingActionResourceWithDescription(
                description: "Tool",
                resource: .command([[toolURL.path]])
            ),
            directories: ["work": URL(fileURLWithPath: "/tmp")]
        )
        let readProfile = String(
            decoding: try sandbox.compilePolicy(descriptor: readOnlyDescriptor).platformPayload,
            as: UTF8.self
        )
        #expect(!readProfile.contains("(allow mach-lookup)\n"))
        #expect(!readProfile.contains("com.apple.dnssd.service"))
        #expect(readProfile.contains("\"/private/tmp/\(toolURL.lastPathComponent)\""))
        #expect(readProfile.contains("\"/private/tmp\""))

        let networkDescriptor = KeepTalkingActionDescriptor(
            action: KeepTalkingActionWithDescription(description: "Net", verbs: [.read, .network]),
            directories: ["work": URL(fileURLWithPath: "/tmp")]
        )
        let networkProfile = String(
            decoding: try sandbox.compilePolicy(descriptor: networkDescriptor).platformPayload,
            as: UTF8.self
        )
        #expect(networkProfile.contains("com.apple.dnssd.service"))
    }

    @Test("ScopeResolver keeps arbitrary slash-prefixed skill params in env and preserves additionalResources")
    func scopeResolverSkillParamsAndMergedResources() throws {
        let skillBundle = KeepTalkingSkillBundle(
            name: "api-skill",
            indexDescription: "Calls API endpoint",
            directory: URL(fileURLWithPath: "/tmp/kt-skill-dir"),
            parameters: [
                "api_route": "/v1/messages",
                "output_dir": "/tmp/kt-skill-out",
                "entry_file": "/tmp/kt-skill-entry.py",
                "root_slash": "/",
            ],
            requiredDirectories: ["output_dir", "root_slash"],
            requiredFiles: ["entry_file"]
        )
        let skillAction = KeepTalkingAction(
            payload: .skill(skillBundle),
            remoteAuthorisable: false,
            blockingAuthorisation: false
        )
        skillAction.descriptor = nil

        let implicit = try #require(ScopeResolver.implicitDescriptor(for: skillAction))
        #expect(implicit.environment?["api_route"] == "/v1/messages")
        #expect(implicit.environment?["root_slash"] == "/")
        #expect(implicit.environment?["output_dir"] == nil)
        #expect(implicit.environment?["entry_file"] == nil)
        #expect(implicit.directories?["output_dir"]?.path == "/tmp/kt-skill-out")
        #expect(implicit.directories?["api_route"] == nil)
        #expect(implicit.directories?["root_slash"] == nil)

        let targetURL = try #require(URL(string: "https://api.example.com"))
        let extraGrant = KeepTalkingActionGrant(
            descriptor: KeepTalkingActionDescriptor(
                action: KeepTalkingActionWithDescription(
                    description: "Fetch",
                    verbs: [.read, .network, .execute]
                ),
                object: KeepTalkingActionResourceWithDescription(
                    description: "Endpoint",
                    resource: .urls([targetURL])
                ),
                environment: ["GRANT_TOKEN": "secret-val"],
                directories: ["cache": URL(fileURLWithPath: "/tmp/kt-grant-cache")],
                directoryDirections: ["cache": .output],
                additionalResources: [.command([["/usr/bin/true"]])]
            ),
            duration: .session,
            grantedByNodeID: UUID()
        )
        let resolved = ScopeResolver.resolvedDescriptor(
            for: filesystemAction(),
            additionalGrants: [extraGrant],
            callerScope: .all
        )
        #expect(resolved.environment?["GRANT_TOKEN"] == "secret-val")
        #expect(resolved.directories?["cache"]?.path == "/tmp/kt-grant-cache")
        #expect(resolved.directoryDirections?["cache"] == .output)
        let extras = resolved.additionalResources ?? []
        #expect(
            extras.contains {
                if case .urls(let urls) = $0 { return urls.contains(targetURL) }
                return false
            })
        #expect(
            extras.contains {
                if case .command(let cmds) = $0 { return cmds.contains(["/usr/bin/true"]) }
                return false
            })
    }
}
#endif
