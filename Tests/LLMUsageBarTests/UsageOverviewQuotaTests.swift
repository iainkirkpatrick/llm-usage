import AppKit
import XCTest
@testable import LLMUsageBar

final class UsageOverviewQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testLiveQuotaShowsRemainingAndCountdownWithLowEmphasis() {
        let window = RateWindow(usedPercent: 100, resetAt: now.addingTimeInterval(8 * 60))
        let cell = UsageOverviewQuota.cell(window, now: now)
        XCTAssertEqual(cell.value, "0%")
        XCTAssertEqual(cell.reset, "8m")
        XCTAssertTrue(cell.emphasis)
    }

    func testResetPassedDoesNotImplyFullQuotaOrStillShowOldPercentage() {
        let window = RateWindow(usedPercent: 100, resetAt: now)
        let cell = UsageOverviewQuota.cell(window, now: now)
        XCTAssertEqual(cell.value, "Reset passed")
        XCTAssertNil(cell.reset)
        XCTAssertFalse(cell.emphasis)
    }

    func testUnknownWindowsAndSmallNonzeroQuotaAreDistinctFromEmpty() {
        XCTAssertEqual(UsageOverviewQuota.cell(nil as RateWindow?, now: now).value, "—")
        XCTAssertEqual(UsageOverviewQuota.cell(remaining: 0.2, resetAt: nil, now: now).value, "<1%")
        let code = UsageOverviewQuota.cell(ClaudeCLIUsageWindow(usedPercent: 30, resetDescription: "3pm (Australia/Sydney)"))
        XCTAssertEqual(code.value, "70%")
        XCTAssertNil(code.reset)
    }

    func testGeminiSummaryUsesTightestNonexpiredBucketWithoutRenamingItsWindow() {
        let expired = AntigravityQuotaBucket(group: "Gemini Flash", window: "5h", name: "5-hour limit",
            remainingPercent: 1, resetAt: now)
        let weekly = AntigravityQuotaBucket(group: "Gemini Pro", window: "weekly", name: "Weekly limit",
            remainingPercent: 25, resetAt: now.addingTimeInterval(100))
        let other = AntigravityQuotaBucket(group: "Gemini Models", window: "5h", name: "Five Hour Limit",
            remainingPercent: 55, resetAt: nil)
        XCTAssertEqual(UsageOverviewQuota.tightestGeminiBucket([expired, weekly, other], now: now)?.group, "Gemini Pro")
        XCTAssertEqual(UsageOverviewQuota.tightestGeminiBucket([expired, weekly, other], now: now)?.window, "weekly")
        XCTAssertNil(UsageOverviewQuota.tightestGeminiBucket([expired], now: now))
    }

    @MainActor func testRowsSortBySoonestUpcomingResetInChosenColumnWithUnknownsLast() {
        func row(_ id: String, _ fiveHour: TimeInterval?, _ weekly: TimeInterval?) -> UsageOverviewRow {
            let cells = [fiveHour, weekly].map { offset in
                UsageOverviewQuota.cell(remaining: 50, resetAt: offset.map { now.addingTimeInterval($0) }, now: now)
            }
            return .init(id: id, title: id, cells: cells) { NSMenu() }
        }
        let section = UsageOverviewSection(id: "s", title: "S", columns: ["5h", "Week"], rows: [
            .init(id: "unavailable", title: "", status: "Unavailable") { NSMenu() },
            row("passed", 30, -10), row("late", 10, 500), row("unknown", nil, nil), row("soon", 20, 100),
        ])
        XCTAssertEqual(section.sorted(byResetIn: "Week").rows.map(\.id), ["soon", "late", "unavailable", "passed", "unknown"])
        XCTAssertEqual(section.sorted(byResetIn: "5h").rows.map(\.id), ["late", "soon", "passed", "unavailable", "unknown"])
        XCTAssertEqual(section.sorted(byResetIn: "Month").rows.map(\.id), section.rows.map(\.id))
    }

    @MainActor func testMenuBarLinesNeverShowElapsedPercentages() {
        func cell(_ remaining: Double, _ offset: TimeInterval) -> UsageOverviewCell {
            UsageOverviewQuota.cell(remaining: remaining, resetAt: now.addingTimeInterval(offset), now: now)
        }
        let live = StatusIconText.lines(for: [cell(72, 3 * 3600), cell(80, 5 * 86_400 + 16 * 3600)], now: now)
        XCTAssertEqual(live.top, "S 72% 3h")
        XCTAssertEqual(live.bottom, "W 80% 5d16h")
        let elapsed = StatusIconText.lines(for: [cell(72, -1), cell(95, 60)], now: now)
        XCTAssertEqual(elapsed.top, "S —")
        XCTAssertEqual(elapsed.bottom, "W 95% 1m")
        XCTAssertEqual(StatusIconText.lines(for: [], now: now).bottom, "W —")
        var gemini = cell(62, 2 * 86_400)
        gemini.menuBarPrefix = "W"
        let single = StatusIconText.lines(for: [gemini], now: now)
        XCTAssertEqual(single.top, "W 62%")
        XCTAssertEqual(single.bottom, "2d")
        for section in ["codex", "claude", "claude-pi", "antigravity", "opencode"] {
            XCTAssertNotNil(StatusIconText.makeImage(sectionID: section, lines: live), section)
        }
    }

    func testClaudeLabelsKeepMatchingLocalPartsDistinctWithoutInventedAliases() {
        XCTAssertEqual(UsageOverviewQuota.claudeLabels(emails: ["me@example.com", "me@example.org", "backup@example.com"]), [
            "me@example.com": "me · example.com", "me@example.org": "me · example.org", "backup@example.com": "backup",
        ])
    }

    func testAntigravityIsOptInForExistingConfigsAndPersistsWhenEnabled() throws {
        var config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"openCodeEnabled":true}"#.utf8))
        XCTAssertFalse(config.antigravityEnabled)
        config.antigravityEnabled = true
        let roundTrip = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        XCTAssertTrue(roundTrip.antigravityEnabled)
        XCTAssertTrue(roundTrip.openCodeEnabled)
    }
}
