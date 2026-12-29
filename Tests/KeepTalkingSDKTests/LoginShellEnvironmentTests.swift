#if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import KeepTalkingSDK

// One at a time: they share the process's environment and its temporary directory.
@Suite(.serialized)
struct LoginShellEnvironmentTests {
    @Test("parse keeps only the NUL-separated entries between the markers")
    func parsesMarkedDump() {
        let marker = "__MARK__"
        var data = Data("profile chatter\nmotd\n".utf8)
        data.append(Data(marker.utf8))
        for entry in [
            "PATH=/opt/homebrew/bin:/usr/bin", "MULTI=line one\nline two", "SHLVL=2", "PWD=/tmp", "_=/usr/bin/env",
            "NOEQUALS", "=empty", "KEEPTALKING_RESOLVING_ENVIRONMENT=1", "EMPTY=",
        ] {
            data.append(Data(entry.utf8))
            data.append(0)
        }
        data.append(Data(marker.utf8))
        data.append(Data("trailing noise".utf8))

        let parsed = KeepTalkingLoginShellEnvironment.parse(data, marker: marker)
        #expect(
            parsed == [
                "PATH": "/opt/homebrew/bin:/usr/bin",
                "MULTI": "line one\nline two",
                "EMPTY": "",
            ])
    }

    @Test("parse yields nothing without two markers")
    func rejectsIncompleteDump() {
        let marker = "__MARK__"
        #expect(KeepTalkingLoginShellEnvironment.parse(Data("no markers".utf8), marker: marker).isEmpty)
        #expect(KeepTalkingLoginShellEnvironment.parse(Data("__MARK__PATH=/x\0".utf8), marker: marker).isEmpty)
        #expect(KeepTalkingLoginShellEnvironment.parse(Data("__MARK____MARK__".utf8), marker: marker).isEmpty)
    }

    @Test("a login shell is found and placeholders are skipped")
    func findsLoginShell() throws {
        let shell = try #require(KeepTalkingLoginShellEnvironment.loginShellPath(environment: [:]))
        #expect(FileManager.default.isExecutableFile(atPath: shell))
        let fromNologin = KeepTalkingLoginShellEnvironment.loginShellPath(
            environment: ["SHELL": "/usr/sbin/nologin"])
        #expect(fromNologin != "/usr/sbin/nologin")
    }

    #if os(macOS)
    @Test("resolving the real login shell yields a PATH and drops shell-run variables")
    func resolvesRealShell() {
        let resolved = KeepTalkingLoginShellEnvironment.resolveNow(timeout: 60)
        #expect(!(resolved["PATH"] ?? "").isEmpty)
        #expect(resolved["SHLVL"] == nil)
        #expect(resolved["PWD"] == nil)
        #expect(resolved[KeepTalkingLoginShellEnvironment.resolvingMarkerVariable] == nil)

        // The merged environment used for spawns carries the shell's PATH.
        let merged = DefaultProcessExecutionSupport.mergedEnvironment(
            for: ["npx"], environment: ["KT_TEST": "1"])
        #expect(merged["KT_TEST"] == "1")
        for component in (resolved["PATH"] ?? "").split(separator: ":") {
            #expect((merged["PATH"] ?? "").split(separator: ":").contains(component))
        }
    }
    #endif

    @Test("uses getpwuid_r, cleans up capture temp files, and supports async resolve")
    func loginShellEnvironmentHardening() async throws {
        #expect(KeepTalkingLoginShellEnvironment.passwdShell(uid: getuid()) != nil)

        let helperURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kt-fake-shell-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\neval \"$4\"\n".utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperURL.path)
        defer { try? FileManager.default.removeItem(at: helperURL) }

        let tempPrefix = "kt-login-env-"
        let tempDir = FileManager.default.temporaryDirectory
        func captureFiles() -> Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? [])
                .filter { $0.hasPrefix(tempPrefix) }
        }
        let beforeFiles = captureFiles()

        let marker = "__KT_BATCH2_\(UUID().uuidString)__"
        let captured = try KeepTalkingLoginShellEnvironment.capture(
            shell: helperURL.path,
            marker: marker,
            environment: ["BATCH2_ENV_KEY": "batch2-value", "PATH": "/usr/bin:/bin"]
        )
        let parsed = KeepTalkingLoginShellEnvironment.parse(captured, marker: marker)
        #expect(parsed["BATCH2_ENV_KEY"] == "batch2-value")

        // Another suite may be starting a shell of its own right now, and its file goes too.
        var leftover = captureFiles().subtracting(beforeFiles)
        let isClean = await eventually {
            leftover.formIntersection(captureFiles())
            return leftover.isEmpty
        }
        #expect(isClean)

        let previousMarker = ProcessInfo.processInfo.environment[
            KeepTalkingLoginShellEnvironment.resolvingMarkerVariable]
        setenv(KeepTalkingLoginShellEnvironment.resolvingMarkerVariable, "1", 1)
        KeepTalkingLoginShellEnvironment.invalidate()
        defer {
            KeepTalkingLoginShellEnvironment.invalidate()
            if let previousMarker {
                setenv(KeepTalkingLoginShellEnvironment.resolvingMarkerVariable, previousMarker, 1)
            } else {
                unsetenv(KeepTalkingLoginShellEnvironment.resolvingMarkerVariable)
            }
        }
        let resolved = await KeepTalkingLoginShellEnvironment.resolveAsync()
        #expect(resolved.isEmpty)
    }
}
#endif
