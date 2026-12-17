import Foundation
import XCTest
@testable import LLMUsageBar

final class ClaudeSwitcherUsageTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-switcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("usage"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testReadsAccountsActiveMarkerAndSnapshots() throws {
        let directory = try self.temporaryDirectory()
        try "a@x.com\t2026-12-14\nB@x.com\t2026-12-14\nc@x.com\t2026-12-14\n\n"
            .write(to: directory.appendingPathComponent("accounts"), atomically: true, encoding: .utf8)
        try "a@x.com\n".write(to: directory.appendingPathComponent("active"), atomically: true, encoding: .utf8)
        try #"""
        {"version":1,"email":"a@x.com","capturedAt":"2026-12-17T02:00:00.000Z","status":"allowed",
         "fiveHour":{"utilization":0.04,"resetsAt":1797492000},"sevenDay":{"utilization":0.21,"resetsAt":1797883200}}
        """#.write(to: directory.appendingPathComponent("usage/a@x.com.json"), atomically: true, encoding: .utf8)
        try "not json".write(to: directory.appendingPathComponent("usage/b@x.com.json"), atomically: true, encoding: .utf8)

        let accounts = try XCTUnwrap(ClaudeSwitcherUsageReader.read(directory: directory))
        XCTAssertEqual(accounts.map(\.email), ["a@x.com", "b@x.com", "c@x.com"])
        XCTAssertEqual(accounts.map(\.isActive), [true, false, false])
        let usage = try XCTUnwrap(accounts[0].usage)
        XCTAssertEqual(usage.capturedAt, Date(timeIntervalSince1970: 1_797_472_800))
        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).remainingPercent, 96, accuracy: 0.001)
        XCTAssertEqual(usage.fiveHour?.resetAt, Date(timeIntervalSince1970: 1_797_492_000))
        XCTAssertEqual(try XCTUnwrap(usage.weekly).remainingPercent, 79, accuracy: 0.001)
        XCTAssertNil(accounts[1].usage)
        XCTAssertNil(accounts[2].usage)
    }

    func testMissingAccountsFileMeansNotInstalled() throws {
        XCTAssertNil(ClaudeSwitcherUsageReader.read(directory: try self.temporaryDirectory()))
    }

    func testRejectsSnapshotsForAnotherAccountOrWithoutUsage() {
        let other = Data(#"{"version":1,"email":"b@x.com","capturedAt":"2026-12-17T02:00:00Z","fiveHour":{"utilization":0.1}}"#.utf8)
        XCTAssertNil(ClaudeSwitcherUsageReader.parseSnapshot(other, email: "a@x.com"))
        let empty = Data(#"{"version":1,"email":"a@x.com","capturedAt":"2026-12-17T02:00:00Z"}"#.utf8)
        XCTAssertNil(ClaudeSwitcherUsageReader.parseSnapshot(empty, email: "a@x.com"))
        let weeklyOnly = Data(#"{"version":1,"email":"a@x.com","capturedAt":"2026-12-17T02:00:00Z","sevenDay":{"utilization":1.5}}"#.utf8)
        let usage = ClaudeSwitcherUsageReader.parseSnapshot(weeklyOnly, email: "a@x.com")
        XCTAssertNil(usage?.fiveHour)
        XCTAssertEqual(usage?.weekly?.remainingPercent, 0)
        XCTAssertNil(usage?.weekly?.resetAt)
    }

    func testAccountsFileIgnoresDuplicatesAndPathLikeNames() {
        XCTAssertEqual(ClaudeSwitcherUsageReader.emails(fromAccountsFile: "a@x.com\t1\nA@X.com\t2\n../evil\t3\n"), ["a@x.com"])
    }

    func testOnlyDropsPiSessionVariablesWhenStartedFromPi() {
        let shell = ["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "HOME": "/Users/me"]
        XCTAssertEqual(AppLaunchEnvironment.inheritedPiSessionNames(shell), [])
        let pi = shell.merging(["PI_CODING_AGENT": "true", "PI_SESSION_ID": "x", "CLAUDE_CODE_OAUTH_TOKEN": "t",
                                "CLAUDE_CONFIG_DIR": "/c"]) { $1 }
        XCTAssertEqual(AppLaunchEnvironment.inheritedPiSessionNames(pi),
                       ["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "CLAUDE_CODE_OAUTH_TOKEN", "PI_CODING_AGENT", "PI_SESSION_ID"])
    }

    func testCentralReadingsMergeWithLocalNewestFirst() throws {
        let directory = try self.temporaryDirectory()
        try "a@x.com\t1\nb@x.com\t1\n".write(to: directory.appendingPathComponent("accounts"), atomically: true, encoding: .utf8)
        try #"{"version":1,"email":"a@x.com","capturedAt":"2026-12-17T02:00:00Z","fiveHour":{"utilization":0.5}}"#
            .write(to: directory.appendingPathComponent("usage/a@x.com.json"), atomically: true, encoding: .utf8)
        try #"{"version":1,"email":"b@x.com","capturedAt":"2026-12-17T02:00:00Z","fiveHour":{"utilization":0.5}}"#
            .write(to: directory.appendingPathComponent("usage/b@x.com.json"), atomically: true, encoding: .utf8)
        let older = ClaudeSwitcherUsage(capturedAt: Date(timeIntervalSince1970: 1_797_400_000),
                                        fiveHour: RateWindow(usedPercent: 90, resetAt: nil), weekly: nil)
        let newer = ClaudeSwitcherUsage(capturedAt: Date(timeIntervalSince1970: 1_797_480_000),
                                        fiveHour: RateWindow(usedPercent: 10, resetAt: nil), weekly: nil)
        let accounts = try XCTUnwrap(ClaudeSwitcherUsageReader.read(
            directory: directory, central: ["a@x.com": older, "b@x.com": newer, "c@x.com": newer]))
        XCTAssertEqual(accounts.map(\.email), ["a@x.com", "b@x.com", "c@x.com"])
        XCTAssertEqual(accounts.map { $0.usage?.fiveHour?.usedPercent }, [50, 10, 10])

        // Central readings alone are enough to show the section.
        let empty = try self.temporaryDirectory()
        XCTAssertEqual(ClaudeSwitcherUsageReader.read(directory: empty, central: ["c@x.com": newer])?.map(\.email), ["c@x.com"])
    }

    func testCentralTargetComesFromPiEnvironmentFile() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var requestedTokenFile: String?
        let file = """
        EXA_API_KEY=ignored
        # export PI_SESSION_SEARCH_API_URL="http://commented"
        export PI_SESSION_SEARCH_API_URL="http://smart-tv-pi:47383/"
        export PI_SESSION_SEARCH_API_TOKEN_FILE="$HOME/.pi/agent/session-search-api.token"
        """
        let target = ClaudeSwitcherUsageReader.centralTarget(piEnvironmentFile: file) { path in
            requestedTokenFile = path
            return "secret"
        }
        XCTAssertEqual(target, .init(url: URL(string: "http://smart-tv-pi:47383/v1/claude-usage")!, token: "secret"))
        XCTAssertEqual(requestedTokenFile, home + "/.pi/agent/session-search-api.token")
        XCTAssertNil(ClaudeSwitcherUsageReader.centralTarget(piEnvironmentFile: "EXA_API_KEY=x"))
        XCTAssertNil(ClaudeSwitcherUsageReader.centralTarget(piEnvironmentFile: nil))
        XCTAssertEqual(ClaudeSwitcherUsageReader.centralTarget(
            piEnvironmentFile: "PI_SESSION_SEARCH_API_URL=https://h\nPI_SESSION_SEARCH_API_TOKEN=t") { _ in nil }?.token, "t")
    }

    func testParsesCentralResponseSkippingInvalidSnapshots() throws {
        let data = Data(#"""
        {"snapshots":[
          {"version":1,"email":"a@x.com","capturedAt":"2026-12-17T02:00:00.000Z","sevenDay":{"utilization":0.25,"resetsAt":1797883200}},
          {"version":1,"email":"../b@x.com","capturedAt":"2026-12-17T02:00:00Z","fiveHour":{"utilization":0.1}},
          {"version":1,"email":"c@x.com","capturedAt":"2026-12-17T02:00:00Z"}
        ]}
        """#.utf8)
        let usage = try XCTUnwrap(ClaudeSwitcherUsageReader.parseCentralResponse(data))
        XCTAssertEqual(Array(usage.keys), ["a@x.com"])
        XCTAssertEqual(usage["a@x.com"]?.weekly?.remainingPercent, 75)
        XCTAssertNil(ClaudeSwitcherUsageReader.parseCentralResponse(Data("[]".utf8)))
    }
}

