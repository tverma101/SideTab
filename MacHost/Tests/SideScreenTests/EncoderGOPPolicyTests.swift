import XCTest
@testable import SideScreen

final class EncoderGOPPolicyTests: XCTestCase {
    func testUSBThirtyAndSixtyUseDifferentSafetyGOPs() {
        XCTAssertEqual(
            EncoderGOPPolicy.safetySeconds(
                isWireless: false,
                frameRate: 30,
                adaptiveUSBEnabled: true
            ),
            1
        )
        XCTAssertEqual(
            EncoderGOPPolicy.safetySeconds(
                isWireless: false,
                frameRate: 60,
                adaptiveUSBEnabled: true
            ),
            3
        )
    }

    func testAdaptiveHighRefreshUSBUsesFiveSecondSafetyGOP() {
        XCTAssertEqual(
            EncoderGOPPolicy.safetySeconds(
                isWireless: false,
                frameRate: 90,
                adaptiveUSBEnabled: true
            ),
            5
        )
        XCTAssertEqual(
            EncoderGOPPolicy.safetySeconds(
                isWireless: false,
                frameRate: 120,
                adaptiveUSBEnabled: true
            ),
            5
        )
    }

    func testExplicitlyDisabledAdaptiveUSBKeepsLegacyOneSecondGOP() {
        XCTAssertEqual(
            EncoderGOPPolicy.safetySeconds(
                isWireless: false,
                frameRate: 120,
                adaptiveUSBEnabled: false
            ),
            1
        )
    }

    func testWirelessUsesThirtySecondSafetyGOP() {
        XCTAssertEqual(
            EncoderGOPPolicy.safetySeconds(
                isWireless: true,
                frameRate: 60,
                adaptiveUSBEnabled: false
            ),
            30
        )
    }

    // MARK: - Duration floor (sparse-frame IDR-storm guard)
    //
    // The frame-count GOPs above span 1-30s at nominal rates. The duration
    // limit programmed alongside them must never undercut that spacing on a
    // sparse stream: at a 1 FPS keepalive a 1s duration limit fires an IDR
    // on essentially every frame. The floor keeps frame count binding.

    func testDurationLimitIsFlooredAtThirtySeconds() {
        XCTAssertGreaterThanOrEqual(
            EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: 30, frameRate: 30),
            30
        )
        XCTAssertGreaterThanOrEqual(
            EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: 180, frameRate: 60),
            30
        )
    }

    func testDurationLimitStaysAboveFrameCountPeriodAtEveryRate() {
        for (frames, fps) in [(30, 30), (60, 60), (180, 60), (450, 90), (600, 120), (1800, 60)] {
            let duration = EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: frames, frameRate: fps)
            XCTAssertGreaterThanOrEqual(
                duration,
                Double(frames) / Double(fps),
                "duration \(duration)s undercuts the \(frames)-frame period at \(fps)fps"
            )
        }
    }

    func testDurationLimitForSparseKeepaliveDoesNotBecomePerFrameIDR() {
        // One GOP stretched over 30 wall-clock seconds at 1 FPS: the duration
        // limit must not fire before the frame count is reached.
        let duration = EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: 30, frameRate: 30)
        XCTAssertGreaterThan(duration, 1, "a 1s duration would IDR every sparse keepalive")
    }

    func testDurationLimitMatchesLongGOPWhenFramePeriodExceedsFloor() {
        XCTAssertEqual(
            EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: 3600, frameRate: 60),
            60,
            accuracy: 0.0001
        )
    }

    func testDurationLimitFallsBackToFloorForDegenerateInputs() {
        XCTAssertEqual(
            EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: 0, frameRate: 60),
            EncoderGOPPolicy.minKeyFrameIntervalDurationSeconds
        )
        XCTAssertEqual(
            EncoderGOPPolicy.keyFrameIntervalDurationSeconds(gopFrames: 60, frameRate: 0),
            EncoderGOPPolicy.minKeyFrameIntervalDurationSeconds
        )
    }
}
