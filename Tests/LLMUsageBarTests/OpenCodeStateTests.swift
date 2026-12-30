import Foundation
import XCTest
@testable import LLMUsageBar

private actor BlockingOpenCodeFetcher: OpenCodeUsageFetching {
    private var blocked: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func fetch() async throws -> OpenCodeSnapshot {
        await withCheckedContinuation {
            blocked = $0
            waiting?.resume()
            waiting = nil
        }
        throw OpenCodeGoError.authenticationRequired
    }

    func waitForRequest() async {
        if blocked == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }
}

private actor RequestLog {
    private(set) var keys: [String] = []
    func add(_ request: URLRequest) -> Int {
        keys.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        return keys.count
    }
}

final class OpenCodeStateTests: XCTestCase {
    private let body = Data(#"""
    {"usage":{"rolling":{"status":"ok","percent":1,"resetsAt":"2026-12-30T06:07:52.000Z"},
    "weekly":{"status":"rate-limited","percent":100,"resetsAt":"2027-01-04T00:00:00Z"},
    "monthly":{"status":"ok","percent":10,"resetsAt":"2027-01-21T01:04:03.000Z"}}}
    """#.utf8)

    private func makeHome(pi: String?, openCode: String?) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("OpenCodeGo-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        for (key, path) in [(pi, ".pi/agent"), (openCode, ".local/share/opencode")] {
            guard let key else { continue }
            let directory = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["opencode-go": ["key": key]])
                .write(to: directory.appendingPathComponent("auth.json"))
        }
        return home
    }

    func testParsesDocumentedMetersIncludingOnePercent() throws {
        let limits = try OpenCodeGoFetcher.parse(body)
        XCTAssertEqual(limits.fiveHour?.remainingPercent, 99)
        XCTAssertEqual(limits.weekly?.remainingPercent, 0)
        XCTAssertEqual(limits.monthly?.remainingPercent, 90)
        XCTAssertEqual(limits.weekly?.resetAt, Date(timeIntervalSince1970: 1_799_020_800))
        XCTAssertThrowsError(try OpenCodeGoFetcher.parse(Data("{}".utf8)))
    }

    func testExpiredPiKeyFallsBackToOpenCodeKey() async throws {
        let log = RequestLog()
        let body = self.body
        let fetcher = OpenCodeGoFetcher(home: try makeHome(pi: "sk-old", openCode: "sk-new")) { request in
            await log.add(request) == 1 ? (Data(), 401) : (body, 200)
        }
        let snapshot = try await fetcher.fetch()
        XCTAssertEqual(snapshot.source, "OpenCode")
        let keys = await log.keys
        XCTAssertEqual(keys, ["Bearer sk-old", "Bearer sk-new"])
    }

    func testCommandAndEnvironmentKeysAreNeverSent() async throws {
        let fetcher = OpenCodeGoFetcher(home: try makeHome(pi: "!op read secret", openCode: "$GO_KEY")) { _ in
            XCTFail("Must not send a request")
            return (Data(), 200)
        }
        do {
            _ = try await fetcher.fetch()
            XCTFail("Expected a missing key")
        } catch {
            XCTAssertEqual(error as? OpenCodeGoError, .missingKey)
        }
    }

    @MainActor
    func testDisablingDiscardsInFlightError() async {
        let fetcher = BlockingOpenCodeFetcher()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenCodeStateTests-\(UUID())")
        var config = AppConfig.default
        config.codexEnabled = false
        config.claudeEnabled = false
        config.piEnabled = false
        config.openCodeEnabled = true
        let handoff = PiCodexCredentialHandoff(
            managedHomeStore: ManagedCodexHomeStore(root: root.appendingPathComponent("homes")),
            piAuthStore: PiAuthStore(authURL: root.appendingPathComponent("pi-auth.json")), journalRoot: root)
        let state = AppState(config: config, openCodeFetcher: fetcher, configSaver: { _ in true },
            piCodexHandoff: handoff, pendingCodexResetURL: root.appendingPathComponent("pending.json"),
            logInfo: { _ in }, logError: { _ in })

        let refresh = Task { await state.refresh(onStart: {}) }
        await fetcher.waitForRequest()
        config.openCodeEnabled = false
        XCTAssertTrue(state.persistConfig(config))
        await fetcher.release()
        await refresh.value
        XCTAssertNil(state.snapshot.openCode)
        XCTAssertTrue(state.snapshot.errors.isEmpty)
    }
}
