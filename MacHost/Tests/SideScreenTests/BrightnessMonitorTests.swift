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

    @MainActor
    func testEventDrivenWatchDeliversAtomicAndInPlacePlistUpdates() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrightnessMonitorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plistURL = dir.appendingPathComponent("pro.betterdisplay.BetterDisplay.plist")
        func writeBrightness(_ fraction: Double, atomic: Bool) throws {
            let root: [String: Any] = [
                "name@Display:2": "SideScreen Display",
                "connected@Display:2": true,
                "value@softwareBrightness-OverlayController@Display:2": fraction
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
            if atomic {
                try data.write(to: plistURL, options: .atomic)
            } else {
                try data.write(to: plistURL, options: [])
            }
        }

        try writeBrightness(0.5, atomic: true)

        // Large poll interval proves updates come from kqueue, not polling.
        // Baseline read arms silently; subsequent atomic rename + in-place
        // writes must deliver via kqueue without polling.
        let monitor = BrightnessMonitor(prefsPath: plistURL.path, pollS: 60.0, debounceS: 0.0)
        var received: [UInt8] = []
        let gotAtomic = expectation(description: "atomic rename brightness")
        let gotInPlace = expectation(description: "in-place write brightness")
        monitor.onBrightness = { value in
            received.append(value)
            if received.count == 1 {
                gotAtomic.fulfill()
            } else if received.count == 2 {
                gotInPlace.fulfill()
            }
        }

        monitor.start()
        defer { monitor.stop() }
        XCTAssertTrue(monitor.usesEventDrivenWatchForTesting)

        // Allow the async baseline stat/read on watchQueue to complete silently.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(received.isEmpty, "initial baseline read must arm silently")

        try writeBrightness(0.75, atomic: true)
        await fulfillment(of: [gotAtomic], timeout: 2.0)
        XCTAssertEqual(received, [NativeBrightnessController.level(forNormalizedValue: 0.75)])

        try await Task.sleep(nanoseconds: 20_000_000)
        try writeBrightness(0.25, atomic: false)
        await fulfillment(of: [gotInPlace], timeout: 2.0)
        XCTAssertEqual(
            received,
            [
                NativeBrightnessController.level(forNormalizedValue: 0.75),
                NativeBrightnessController.level(forNormalizedValue: 0.25)
            ]
        )
    }

    @MainActor
    func testRapidStopStartDoesNotWedgeKqueueFileWatch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrightnessMonitorRaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plistURL = dir.appendingPathComponent("pro.betterdisplay.BetterDisplay.plist")
        func writeBrightness(_ fraction: Double, atomic: Bool) throws {
            let root: [String: Any] = [
                "name@Display:2": "SideScreen Display",
                "connected@Display:2": true,
                "value@softwareBrightness-OverlayController@Display:2": fraction
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
            try data.write(to: plistURL, options: atomic ? .atomic : [])
        }
        try writeBrightness(0.5, atomic: true)

        let monitor = BrightnessMonitor(prefsPath: plistURL.path, pollS: 60.0, debounceS: 0.0)
        var received: [UInt8] = []
        let gotUpdate = expectation(description: "in-place update after rapid stop/start")
        monitor.onBrightness = { value in
            received.append(value)
            if received.count == 1 { gotUpdate.fulfill() }
        }

        // Rapid stop/start cycles queue competing watchQueue setup blocks for
        // earlier generations; generation-fenced WatcherState must ensure the
        // newest generation installs its file watch and delivers updates.
        for _ in 0..<5 {
            monitor.start()
            monitor.stop()
        }
        monitor.start()
        defer { monitor.stop() }
        XCTAssertTrue(monitor.usesEventDrivenWatchForTesting)

        try await Task.sleep(nanoseconds: 150_000_000)
        try writeBrightness(0.3, atomic: false)
        await fulfillment(of: [gotUpdate], timeout: 2.0)
        XCTAssertEqual(received, [NativeBrightnessController.level(forNormalizedValue: 0.3)])
    }
}
