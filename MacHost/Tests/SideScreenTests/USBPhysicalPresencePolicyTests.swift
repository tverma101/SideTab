import XCTest
@testable import SideScreen

final class USBPhysicalPresencePolicyTests: XCTestCase {
    func testUnknownAndAmbiguousDevicesDoNotBind() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.observe(physicalSerials: []))
        XCTAssertFalse(policy.observe(physicalSerials: ["original", "other"], verifiedSerial: "original"))
        XCTAssertFalse(policy.observe(physicalSerials: ["original"]))
        XCTAssertNil(policy.boundSerial)
        XCTAssertFalse(policy.observe(physicalSerials: ["original"], verifiedSerial: "original"))
        XCTAssertEqual(policy.boundSerial, "original")
    }

    func testDifferentTabletDoesNotReplaceBoundDeviceAndFailuresBreakStreak() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.observe(physicalSerials: ["original"], verifiedSerial: "original"))
        XCTAssertFalse(policy.observe(physicalSerials: ["other"], verifiedSerial: "other"))
        XCTAssertFalse(policy.observe(physicalSerials: nil))
        XCTAssertFalse(policy.observe(physicalSerials: []))
        XCTAssertFalse(policy.observe(physicalSerials: ["original", "other"]))
        XCTAssertFalse(policy.observe(physicalSerials: ["other"], verifiedSerial: "other"))
        XCTAssertTrue(policy.observe(physicalSerials: ["other"], verifiedSerial: "other"))
        XCTAssertEqual(policy.boundSerial, "original")
    }

    func testADBListRequiresHeaderAndDoesNotConfuseWirelessWithPhysicalOrOfflineWithAbsent() {
        XCTAssertNil(StatusDetector.physicalUSBSerialsForPresence(from: "adb: server not responding"))
        XCTAssertEqual(StatusDetector.physicalUSBSerialsForPresence(from: "List of devices attached\r\n\r\n"), [])
        let output = """
            List of devices attached
            192.0.2.1:5555 device product:other
            adb-tablet._adb-tls-connect._tcp device product:other
            USB1 offline usb:1-1 transport_id:2
            USB2 unauthorized usb:1-2 transport_id:3
            """
        XCTAssertEqual(StatusDetector.physicalUSBSerialsForPresence(from: output), ["USB1", "USB2"])
    }
}
