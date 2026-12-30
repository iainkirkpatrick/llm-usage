import Darwin
import Foundation
import XCTest
@testable import LLMUsageBar

final class AntigravityUsageFetcherTests: XCTestCase {
    private let active = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.963,"reset_time":"2027-01-02T11:34:42Z","extra":true},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-12-30T07:26:32Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1}]}],"metadata":{}},"extra":{}},"extra":[]}"#
    private let capture = Date(timeIntervalSince1970: 42)

    private func parse(_ json: String) throws -> AntigravitySnapshot {
        try AntigravityUsageFetcher.parse(Data(json.utf8), updatedAt: capture)
    }

    private func usage(_ groups: String) -> String {
        #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":\#(groups)}}}"#
    }

    func testActiveShape() throws {
        let snapshot = try parse(active)
        XCTAssertEqual(snapshot.updatedAt, capture)
        XCTAssertEqual(snapshot.buckets.map(\.group), ["Gemini Models", "Gemini Models"])
        XCTAssertEqual(snapshot.buckets.map(\.window), ["weekly", "5h"])
        XCTAssertEqual(snapshot.buckets.map(\.name), ["Weekly Limit Remaining", "Five Hour Limit Remaining"])
        XCTAssertEqual(snapshot.buckets.count, 2)
        XCTAssertEqual(try XCTUnwrap(snapshot.buckets.first).remainingPercent, 96.3, accuracy: 0.0001)
        XCTAssertEqual(snapshot.buckets.last?.remainingPercent, 100)
        let iso = ISO8601DateFormatter()
        XCTAssertEqual(snapshot.buckets.map(\.resetAt), [iso.date(from: "2027-01-02T11:34:42Z"),
                                                        iso.date(from: "2026-12-30T07:26:32Z")])
    }

    func testAlternateGeminiGroupsAndDateFormats() throws {
        let result = try parse(usage(#"""
        [
          {"name":" Google GEMINI – Pro ","buckets":[{"window":"weekly","remaining_fraction":0,"reset_time":"2027-01-02T13:34:42.123456789+02:00"}]},
          {"name":"Gemini-Flash","buckets":[{"name":" Fast ","window":" custom ","remaining_fraction":0.5,"reset_time":"2027-01-02T06:34:42-0500"}]},
          {"name":"Gemini and Claude","buckets":[{"window":"weekly","remaining_fraction":1}]},
          {"name":"GPT-5 / Gemini","buckets":[{"window":"weekly","remaining_fraction":1}]},
          {"name":"NotGemini","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":1}]},
          {"name":"3P Gemini","buckets":[{"window":"weekly","remaining_fraction":1}]}
        ]
        """#))
        XCTAssertEqual(result.buckets.map(\.group), ["Google GEMINI – Pro", "Gemini-Flash"])
        XCTAssertEqual(result.buckets.map(\.window), ["weekly", "custom"])
        XCTAssertEqual(result.buckets.map(\.name), ["weekly", "Fast"])
        XCTAssertEqual(result.buckets.map(\.remainingPercent), [0, 50])
        let baseline = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-02T11:34:42Z"))
        XCTAssertEqual(try XCTUnwrap(result.buckets.first?.resetAt).timeIntervalSince(baseline),
                       0.123456789, accuracy: 0.000001)
        XCTAssertEqual(result.buckets.last?.resetAt, baseline)
    }

    func testSkipsMalformedAndCountOnlyRowsButKeepsValidFractionsWithoutReset() throws {
        let result = try parse(usage(#"""
        [null, 42, {"name":2,"buckets":[]}, {"name":"Gemini"}, {"name":"Gemini","buckets":{}},
         {"name":"Gemini","buckets":[null, false, {},
          {"id":"3P-weekly","window":"skip","remaining_fraction":1},
          {"window":"skip","remaining_count":12}, {"window":"skip","remaining_fraction":null},
          {"window":"skip","remaining_fraction":true}, {"window":"skip","remaining_fraction":"0.5"},
          {"window":"skip","remaining_fraction":-0.01}, {"window":"skip","remaining_fraction":1.01},
          {"window":"skip","remaining_fraction":1e999}, {"remaining_fraction":1},
          {"window":" ","remaining_fraction":1}, {"window":5,"remaining_fraction":1},
          {"window":"missing","name":5,"remaining_fraction":0.5,"unknown":[1]},
          {"window":"null","remaining_fraction":0.1,"reset_time":null},
          {"window":"number","remaining_fraction":0.2,"reset_time":1798889682},
          {"window":"garbage","remaining_fraction":0.3,"reset_time":"2027-01-02T11:34:42Zgarbage"},
          {"window":"impossible","remaining_fraction":0.4,"reset_time":"2027-02-30T11:34:42Z"},
          {"window":"no-zone","remaining_fraction":0.6,"reset_time":"2027-01-02T11:34:42"}
         ]}]
        """#))
        XCTAssertEqual(result.buckets.map(\.window), ["missing", "null", "number", "garbage", "impossible", "no-zone"])
        XCTAssertEqual(result.buckets.first?.name, "missing")
        XCTAssertTrue(result.buckets.allSatisfy { $0.resetAt == nil })
        XCTAssertTrue(try parse(usage("[]")).buckets.isEmpty)
        XCTAssertTrue(try parse(usage(#"[{"name":"Claude","buckets":[]}]"#)).buckets.isEmpty)
    }

    func testRejectsFailedOrUnrecognizedEnvelopesWithoutDiagnostics() {
        for json in ["not json PRIVATE", "[]", "{}", #"{"status":true}"#,
                     active.replacingOccurrences(of: "SUCCESS", with: "PRIVATE"),
                     active.replacingOccurrences(of: #""usage""#, with: #""PRIVATE""#),
                     #"{"status":"SUCCESS","command":{"name":"usage","data":{"PRIVATE":[]}}}"#,
                     usage("null"), usage("{}"), usage("\"PRIVATE\"")] {
            XCTAssertThrowsError(try parse(json)) {
                XCTAssertEqual($0 as? AntigravityUsageError, .invalidResponse)
                XCTAssertFalse($0.localizedDescription.contains("PRIVATE"))
            }
        }
    }

    func testDiscoveryRejectsRelativeAndCWDAndSupportsOverrideAndGUIPaths() throws {
        let root = try directory()
        let home = root.appendingPathComponent("home")
        let cwd = root.appendingPathComponent("repo")
        let shellBin = root.appendingPathComponent("shell-bin")
        let local = try script("exit 0", at: home.appendingPathComponent(".local/bin/agy"))
        let user = try script("exit 0", at: home.appendingPathComponent("bin/agy"))
        let shell = try script("exit 0", at: shellBin.appendingPathComponent("agy"))
        let inCWD = try script("exit 0", at: cwd.appendingPathComponent("agy"))
        let custom = try script("exit 0", at: root.appendingPathComponent("custom"))
        let cwdAlias = root.appendingPathComponent("repo-alias")
        try FileManager.default.createSymbolicLink(at: cwdAlias, withDestinationURL: cwd)
        let redirected = root.appendingPathComponent("redirected")
        try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: inCWD)

        let directories = AntigravityUsageFetcher.searchDirectories(
            environment: ["PATH": ":.:bin:\(cwd.path):\(cwdAlias.path):\(shellBin.path):/"], home: home, cwd: cwd)
        XCTAssertEqual(directories.first?.path, shellBin.resolvingSymlinksInPath().path)
        XCTAssertEqual(directories.count, Set(directories.map(\.path)).count)
        func discover(_ override: String?, _ dirs: [URL] = []) -> String? {
            AntigravityUsageFetcher.findExecutable(override: override, directories: dirs, cwd: cwd)?
                .resolvingSymlinksInPath().path
        }
        XCTAssertEqual(discover(custom.path, directories), custom.resolvingSymlinksInPath().path)
        XCTAssertEqual(discover("./custom", directories), shell.resolvingSymlinksInPath().path)
        XCTAssertEqual(discover(shellBin.path, directories), shell.resolvingSymlinksInPath().path)
        XCTAssertEqual(discover(inCWD.path, directories), shell.resolvingSymlinksInPath().path)
        XCTAssertEqual(discover(redirected.path, directories), shell.resolvingSymlinksInPath().path)
        let guiDirectories = AntigravityUsageFetcher.searchDirectories(environment: [:], home: home, cwd: cwd)
        XCTAssertEqual(discover(nil, guiDirectories), user.resolvingSymlinksInPath().path)
        try FileManager.default.removeItem(at: user)
        XCTAssertEqual(discover(nil, guiDirectories), local.resolvingSymlinksInPath().path)
        XCTAssertNil(discover("./custom"))
    }

    func testProcessUsesOnlyUsageArgumentsNoninteractiveIOAndSafeWorkingDirectory() async throws {
        let root = try directory()
        let cli = try script("""
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] && [ "$PWD" = / ] || exit 99
        [ "$HOME" = '\(root.path)' ] && [ "$LANG" = C ] && [ "$TMPDIR" = '\(root.path)' ] || exit 96
        [ "$XDG_CONFIG_HOME" = '\(root.path)/config' ] || exit 95
        [ -z "${OPENAI_API_KEY+x}${ANTHROPIC_API_KEY+x}${GOOGLE_APPLICATION_CREDENTIALS+x}" ] || exit 94
        [ -z "${AGY_UNDOCUMENTED+x}${XDG_UNRELATED_SECRET+x}${LLM_BAR_AGY_PATH+x}" ] || exit 93
        if IFS= read -r line; then exit 98; fi
        case ":$PATH:" in *:.:*|*::*) exit 97;; esac
        printf 'PRIVATE stderr' >&2
        printf '%s' '\(active)'
        """, at: root.appendingPathComponent("cli with spaces"))
        let start = Date()
        let result = try await AntigravityUsageFetcher().fetch(
            environment: ["LLM_BAR_AGY_PATH": cli.path, "PATH": ":.:relative:/usr/bin:",
                          "HOME": "/not-the-supplied-home", "LANG": "C", "TMPDIR": root.path,
                          "XDG_CONFIG_HOME": root.path + "/config", "XDG_UNRELATED_SECRET": "sentinel",
                          "OPENAI_API_KEY": "sentinel", "ANTHROPIC_API_KEY": "sentinel",
                          "GOOGLE_APPLICATION_CREDENTIALS": "sentinel", "AGY_UNDOCUMENTED": "sentinel"], home: root)
        XCTAssertEqual(result.buckets.count, 2)
        XCTAssertGreaterThanOrEqual(result.updatedAt, start)
    }

    func testProcessFailureTimeoutAndOutputLimit() async throws {
        let root = try directory()
        let cases: [(String, Duration, AntigravityUsageError)] = [
            ("printf 'PRIVATE' >&2; printf '%s' '\(active)'; exit 12", .seconds(3), .commandFailed),
            ("trap '' TERM; exec /bin/sleep 10", .milliseconds(150), .timedOut),
            ("exec /usr/bin/yes PRIVATE", .seconds(3), .outputTooLarge),
        ]
        for (index, entry) in cases.enumerated() {
            let (body, timeout, expected) = entry
            let cli = try script(body, at: root.appendingPathComponent("fixture-\(index)"))
            do {
                _ = try await AntigravityUsageFetcher().fetch(environment: ["LLM_BAR_AGY_PATH": cli.path],
                                                              home: root, timeout: timeout)
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? AntigravityUsageError, expected)
                XCTAssertFalse(error.localizedDescription.contains("PRIVATE"))
            }
        }
    }

    func testCancellationStopsInFlightProcessGroup() async throws {
        let root = try directory()
        let cli = try script(#"""
        trap '' TERM
        /bin/sleep 10 &
        child=$!
        printf '%s\n' "$$" > "$HOME/leader"
        printf '%s\n' "$child" > "$HOME/descendant"
        wait "$child"
        """#, at: root.appendingPathComponent("fixture"))
        let task = Task {
            try await AntigravityUsageFetcher().fetch(
                environment: ["LLM_BAR_AGY_PATH": cli.path], home: root, timeout: .seconds(3))
        }
        defer { task.cancel() }
        let leader = try await readPID(root.appendingPathComponent("leader"))
        let descendant = try await readPID(root.appendingPathComponent("descendant"))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        try await assertGone(leader)
        try await assertGone(descendant)
    }

    func testTimeoutKillsDescendantHoldingStdoutAfterLeaderExits() async throws {
        let root = try directory()
        let cli = try script(#"""
        trap '' TERM
        /bin/sleep 10 &
        printf '%s\n' "$!" > "$HOME/pid"
        exit 0
        """#, at: root.appendingPathComponent("fixture"))
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await AntigravityUsageFetcher().fetch(
                environment: ["LLM_BAR_AGY_PATH": cli.path], home: root, timeout: .seconds(1))
            XCTFail("Expected timeout while descendant holds stdout open")
        } catch {
            XCTAssertEqual(error as? AntigravityUsageError, .timedOut)
        }
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(3))
        let descendant = try await readPID(root.appendingPathComponent("pid"))
        try await assertGone(descendant)
    }

    private func readPID(_ marker: URL) async throws -> Int32 {
        var pid: Int32?
        for _ in 0..<100 {
            if let contents = try? String(contentsOf: marker, encoding: .utf8),
               let running = Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines)), running > 0 {
                pid = running
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(pid)
    }

    private func assertGone(_ child: Int32) async throws {
        for _ in 0..<100 {
            if kill(child, 0) == -1 && errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Child still exists after cancellation")
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func script(_ script: String, at url: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
