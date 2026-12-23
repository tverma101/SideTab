import XCTest
@testable import SideScreen

final class USBPhysicalPresencePolicyTests: XCTestCase {
    func testSameSerialReplugRemovesTheOriginalRegistryAttachment() {
        var policy = USBPhysicalPresencePolicy()
        XCTAssertFalse(policy.registryAttachmentWasRemoved(from: [:]))
        policy.bind(serial: "original", attachments: [1: "original", 2: "other"])
        XCTAssertFalse(policy.registryAttachmentWasRemoved(from: [1: "original", 2: "other"]))
        XCTAssertTrue(policy.registryAttachmentWasRemoved(from: [2: "other", 3: "original"]))
    }

    func testDifferentTabletDoesNotReplaceBoundDeviceAndFailuresBreakStreak() {
        var policy = USBPhysicalPresencePolicy()
        policy.bind(serial: "original", attachments: nil)
        policy.bind(serial: "other", attachments: [2: "other"])
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: nil))
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: []))
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: ["original", "other"]))
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertTrue(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertEqual(policy.boundSerial, "original")
    }

    /// Once two consecutive inventories confirm absence, every later absence
    /// must keep reporting removal. Returning true only on the exact second
    /// sample let a missed disconnect permanently disable the fallback until
    /// the tablet returned.
    func testAbsenceKeepsReportingRemovalAfterTheSecondInventory() {
        var policy = USBPhysicalPresencePolicy()
        policy.bind(serial: "original", attachments: nil)
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertTrue(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertTrue(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: ["original"]))
        XCTAssertFalse(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
        XCTAssertTrue(policy.adbAttachmentWasRemoved(physicalSerials: ["other"]))
    }

    func testOnlyTheUniqueVideoMappingOwnerCanBindAsPhysicalUSB() {
        let output = """
            List of devices attached
            USB1 device usb:1-1 transport_id:2
            USB2 device usb:1-2 transport_id:3
            192.0.2.1:5555 device transport_id:4
            """
        let mapped = "UsbFfs tcp:54321 tcp:54321"
        func owner(_ reverseLists: [String: String]) -> String? {
            StatusDetector.physicalUSBClientSerial(from: output, videoPort: 54321) { reverseLists[$0] }
        }
        XCTAssertEqual(owner(["USB1": mapped, "USB2": "", "192.0.2.1:5555": ""]), "USB1")
        XCTAssertNil(owner(["USB1": mapped, "USB2": "", "192.0.2.1:5555": mapped]))
        XCTAssertNil(owner(["USB1": "", "USB2": "", "192.0.2.1:5555": mapped]))
        XCTAssertNil(owner(["USB1": mapped, "USB2": ""]))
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
