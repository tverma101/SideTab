import XCTest
@testable import SideScreen

final class USBPhysicalPresencePolicyTests: XCTestCase {
    func testOneAbsentProbeDoesNotEndSession() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.observe(.absent))
    }

    func testConsecutiveAbsentProbesEndSession() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.observe(.absent))
        XCTAssertTrue(policy.observe(.absent))
    }

    func testPresentProbeResetsAbsenceEvidence() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.observe(.absent))
        XCTAssertFalse(policy.observe(.present))
        XCTAssertFalse(policy.observe(.absent))
        XCTAssertTrue(policy.observe(.absent))
    }

    func testInconclusiveProbeNeitherKillsNorClearsEvidence() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.observe(.absent))
        XCTAssertFalse(policy.observe(.inconclusive))
        XCTAssertTrue(policy.observe(.absent))
    }

    func testBoundSerialMustRemainVisible() {
        XCTAssertEqual(
            USBPhysicalPresencePolicy.sample(readySerials: ["other-device"], boundSerial: "tablet-serial"),
            .absent
        )
        XCTAssertEqual(
            USBPhysicalPresencePolicy.sample(readySerials: ["other-device", "tablet-serial"], boundSerial: "tablet-serial"),
            .present
        )
    }

    func testUnboundFallbackUsesAnyPhysicalUSBDevice() {
        XCTAssertEqual(USBPhysicalPresencePolicy.sample(readySerials: [], boundSerial: nil), .absent)
        XCTAssertEqual(USBPhysicalPresencePolicy.sample(readySerials: ["any-device"], boundSerial: nil), .present)
        XCTAssertEqual(USBPhysicalPresencePolicy.sample(readySerials: nil, boundSerial: nil), .inconclusive)
    }
}
