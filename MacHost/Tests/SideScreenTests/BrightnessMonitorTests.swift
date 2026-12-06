import XCTest
@testable import SideScreen

final class BrightnessMonitorTests: XCTestCase {
    @MainActor
    func testParsePrefsDictionaryHandlesMultipleAtSignsInSoftwareBrightnessKey() {
        let root: [String: Any] = [
            "name@Display:2": "SideScreen Display",
            "connected@Display:2": true,
            "value@softwareBrightness-OverlayController@Display:2": 0.25,
            "name@Display:10": "SideTab Display",
            "connected@Display:10": true,
            "value@softwareBrightness-OverlayController@Display:10": 0.75,
            "unrelatedKey": "ignored"
        ]

        let parsed = BrightnessMonitor.parsePrefsDictionary(root)
        XCTAssertEqual(parsed["2"]?["name"] as? String, "SideScreen Display")
        XCTAssertEqual(parsed["2"]?["connected"] as? Bool, true)
        XCTAssertEqual(parsed["2"]?["value"] as? Double ?? -1, 0.25, accuracy: 0.0001)

        XCTAssertEqual(parsed["10"]?["name"] as? String, "SideTab Display")
        XCTAssertEqual(parsed["10"]?["connected"] as? Bool, true)
        XCTAssertEqual(parsed["10"]?["value"] as? Double ?? -1, 0.75, accuracy: 0.0001)
        XCTAssertEqual(parsed.count, 2)
    }
}
