import XCTest
@testable import SideScreen

final class EncoderRateControlPolicyTests: XCTestCase {
    func testUSBBitrateAbovePresetWinsInsteadOfBeingDropped() {
        // Previously, USB bitrates under 100 Mbps were silently ignored whenever
        // they exceeded the quality preset.
        let resolved = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 25,
                uiBitrateMbps: 60,
                gamingBoost: false,
                isWireless: false,
                experimentalBitrateMbps: nil,
                sessionCapMbps: nil
            )
        )

        XCTAssertEqual(resolved.targetMbps, 60)
        XCTAssertEqual(resolved.peakMbps, 90)
        XCTAssertEqual(resolved.source, .userBitrate)
        XCTAssertFalse(resolved.clampedInput)
    }

    func testUSBBitrateBelowPresetKeepsPresetFloor() {
        let resolved = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 45,
                uiBitrateMbps: 20,
                gamingBoost: false,
                isWireless: false,
                experimentalBitrateMbps: nil,
                sessionCapMbps: nil
            )
        )

        XCTAssertEqual(resolved.targetMbps, 45)
        XCTAssertEqual(resolved.peakMbps, 67)
        XCTAssertEqual(resolved.source, .qualityPreset)
        XCTAssertFalse(resolved.clampedInput)
    }

    func testWirelessIgnoresHighUSBBitrateAndHonorsSessionCap() {
        let capped = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 60,
                uiBitrateMbps: 120,
                gamingBoost: false,
                isWireless: true,
                experimentalBitrateMbps: nil,
                sessionCapMbps: WirelessFreshnessPolicy.averageBitrateMbps
            )
        )

        XCTAssertEqual(capped.targetMbps, WirelessFreshnessPolicy.averageBitrateMbps)
        XCTAssertLessThanOrEqual(capped.peakMbps, WirelessFreshnessPolicy.peakBitrateMbps)
        XCTAssertEqual(capped.source, .wirelessPreset)
        XCTAssertFalse(capped.clampedInput)

        let lowerPreset = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 25,
                uiBitrateMbps: 120,
                gamingBoost: false,
                isWireless: true,
                experimentalBitrateMbps: nil,
                sessionCapMbps: WirelessFreshnessPolicy.averageBitrateMbps
            )
        )
        XCTAssertEqual(lowerPreset.targetMbps, 25)
        XCTAssertEqual(lowerPreset.source, .wirelessPreset)
    }

    func testGamingBoostUsesPresetAndIgnoresHigherUIBitrate() {
        let resolved = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 6,
                uiBitrateMbps: 80,
                gamingBoost: true,
                isWireless: false,
                experimentalBitrateMbps: nil,
                sessionCapMbps: nil
            )
        )

        XCTAssertEqual(resolved.targetMbps, 6)
        XCTAssertEqual(resolved.peakMbps, 9)
        XCTAssertEqual(resolved.source, .gamingBoost)
    }

    func testPositiveExperimentalOverrideWinsAndNonPositiveIsIgnored() {
        let active = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 25,
                uiBitrateMbps: 40,
                gamingBoost: true,
                isWireless: false,
                experimentalBitrateMbps: 15,
                sessionCapMbps: nil
            )
        )
        XCTAssertEqual(active.targetMbps, 15)
        XCTAssertEqual(active.source, .experimental)

        for unset in [0, -5] {
            let ignored = EncoderRateControlPolicy.resolve(
                .init(
                    qualityPresetMbps: 25,
                    uiBitrateMbps: 60,
                    gamingBoost: false,
                    isWireless: false,
                    experimentalBitrateMbps: unset,
                    sessionCapMbps: nil
                )
            )
            XCTAssertEqual(ignored.targetMbps, 60)
            XCTAssertEqual(ignored.source, .userBitrate)
            XCTAssertFalse(ignored.clampedInput)
        }
    }

    func testOutOfRangeValuesClampIntoVideoToolboxBounds() {
        let tooHigh = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 25,
                uiBitrateMbps: 5_000,
                gamingBoost: false,
                isWireless: false,
                experimentalBitrateMbps: nil,
                sessionCapMbps: nil
            )
        )
        XCTAssertEqual(tooHigh.targetMbps, EncoderRateControlPolicy.ceilingMbps)
        XCTAssertTrue(tooHigh.clampedInput)

        let tooLow = EncoderRateControlPolicy.resolve(
            .init(
                qualityPresetMbps: 0,
                uiBitrateMbps: -10,
                gamingBoost: false,
                isWireless: false,
                experimentalBitrateMbps: nil,
                sessionCapMbps: nil
            )
        )
        XCTAssertEqual(tooLow.targetMbps, EncoderRateControlPolicy.floorMbps)
        XCTAssertTrue(tooLow.clampedInput)
    }
}
