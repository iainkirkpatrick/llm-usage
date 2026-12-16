import Foundation
import XCTest
@testable import LLMUsageBar

final class PiArchiveConfigTests: XCTestCase {
    func testArchiveSettingIsOptionalAndRoundTrips() throws {
        let decoder = JSONDecoder()
        let config = try decoder.decode(AppConfig.self, from: Data("{}".utf8))
        XCTAssertTrue(config.piArchiveDirectories.isEmpty)
        XCTAssertNil(config.piLocalDeviceID)
        XCTAssertTrue(config.piArchiveDeviceIDs.isEmpty)

        var updated = config
        updated.piArchiveDirectories = ["~/archive/mba", "~/archive/macbookair"]
        updated.piLocalDeviceID = "mba"
        updated.piArchiveDeviceIDs = ["~/archive/mba": "mba", "~/archive/macbookair": "macbookair"]
        let encoded = try JSONEncoder().encode(updated)
        XCTAssertEqual(try decoder.decode(AppConfig.self, from: encoded), updated)
    }

    func testInvalidDeviceLabelDoesNotDiscardValidMappings() throws {
        let data = Data(#"{"piArchiveDeviceIDs":{"~/archive/mba":"mba","~/archive/bad":123}}"#.utf8)
        let config = try JSONDecoder().decode(AppConfig.self, from: data)
        XCTAssertEqual(config.piArchiveDeviceIDs, ["~/archive/mba": "mba"])
    }

    func testSinglePathAndInvalidArchiveSettingDoNotResetOtherSettings() throws {
        let decoder = JSONDecoder()
        let single = Data(#"{"piArchiveDirectories":"~/archive/mba","refreshIntervalSeconds":60}"#.utf8)
        let config = try decoder.decode(AppConfig.self, from: single)
        XCTAssertEqual(config.piArchiveDirectories, ["~/archive/mba"])
        XCTAssertEqual(config.refreshIntervalSeconds, 60)

        let invalid = Data(#"{"piArchiveDirectories":true,"refreshIntervalSeconds":60}"#.utf8)
        let fallback = try decoder.decode(AppConfig.self, from: invalid)
        XCTAssertTrue(fallback.piArchiveDirectories.isEmpty)
        XCTAssertEqual(fallback.refreshIntervalSeconds, 60)
    }
}
