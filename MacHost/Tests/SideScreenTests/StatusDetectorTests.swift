import XCTest
@testable import SideScreen

final class StatusDetectorTests: XCTestCase {
    func testLiveStreamWithoutPhysicalSerialDoesNotClaimUsbDetection() {
        let live = ADBUSBDeviceStatus.connected(serial: nil)
        XCTAssertEqual(live.label, "Stream active")
        XCTAssertTrue(live.hint.contains("does not verify"))
        XCTAssertNil(live.readySerial)
        XCTAssertEqual(ADBUSBDeviceStatus.connected(serial: "USB_SERIAL").label, "Detected")
    }

    func testUsbSerialsIgnoreReadyWifiTransport() {
        let output = """
        List of devices attached
        TABLET0001\tdevice usb:0-2 product:tablet_wifi model:Tablet_X1 device:tablet_wifi transport_id:3
        192.168.1.130:45809\tdevice product:tablet_wifi model:Tablet_X1 device:tablet_wifi transport_id:1
        unauthorized-device\tunauthorized usb:0-3
        offline-device\toffline usb:0-4
        """

        XCTAssertEqual(StatusDetector.usbSerials(from: output), ["TABLET0001"])
    }

    func testUsbSerialsAcceptSpaceSeparatedDeviceListing() {
        let output = """
        List of devices attached
        USB_SERIAL device usb:1-4 product:test model:Tablet device:test transport_id:7
        WIFI_SERIAL device product:test model:Tablet device:test transport_id:8
        """

        XCTAssertEqual(StatusDetector.usbSerials(from: output), ["USB_SERIAL"])
    }

    func testUsbStatusExplainsAuthorizationAndOfflineStates() {
        XCTAssertEqual(
            StatusDetector.usbDeviceStatus(from: "TABLET0001 unauthorized usb:0-2 model:Tablet_X1"),
            .authorizationRequired(serial: "TABLET0001")
        )
        XCTAssertEqual(
            StatusDetector.usbDeviceStatus(from: "TABLET0001 offline usb:0-2 model:Tablet_X1"),
            .offline(serial: "TABLET0001")
        )
        XCTAssertEqual(StatusDetector.usbDeviceStatus(from: "List of devices attached"), .notDetected)
    }

    func testReadyPhysicalUsbDeviceTakesPriorityOverUnauthorizedDevices() {
        let output = """
        List of devices attached
        unauthorized-device unauthorized usb:0-3
        TABLET0001 device usb:0-2 model:Tablet_X1
        192.168.1.130:45809 device model:Tablet_X1
        """

        XCTAssertEqual(
            StatusDetector.usbDeviceStatus(from: output),
            .connected(serial: "TABLET0001")
        )
    }

    func testReverseMappingParserMatchesWholePortFields() {
        let output = """
        host-17 tcp:54321 tcp:54321
        UsbFfs tcp:54323 tcp:54323
        """

        XCTAssertTrue(StatusDetector.reverseMappingConfigured(in: output, port: 54321))
        XCTAssertTrue(StatusDetector.reverseMappingConfigured(in: output, port: 54323))
        XCTAssertFalse(StatusDetector.reverseMappingConfigured(in: output, port: 5432))
        XCTAssertFalse(
            StatusDetector.reverseMappingConfigured(
                in: "host-17 tcp:543210 tcp:543210",
                port: 54321
            )
        )
    }

    func testServerUnreachableIsActionableAndBlamesTheServerNotTheCable() {
        let status = ADBUSBDeviceStatus.serverUnreachable

        XCTAssertTrue(status.needsAction)
        XCTAssertFalse(status.isConnected)
        XCTAssertNil(status.readySerial)
        XCTAssertEqual(status.label, "ADB not responding")
        XCTAssertTrue(status.hint.contains("Repair USB Bridge"))
        XCTAssertFalse(status.hint.contains("cable"))
    }

    // MARK: - Attached but missing from ADB

    func testCableWithoutAnADBListingIsReportedAsLost() {
        XCTAssertEqual(StatusDetector.refine(.notDetected, debuggingInterfaceAttached: { true }), .attachedButUnlisted)
        XCTAssertEqual(StatusDetector.refine(.notDetected, debuggingInterfaceAttached: { false }), .notDetected)
        XCTAssertTrue(ADBUSBDeviceStatus.attachedButUnlisted.needsAction)
        XCTAssertFalse(ADBUSBDeviceStatus.attachedButUnlisted.isConnected)
    }

    func testAListedTabletSkipsTheCableLookup() {
        let status = StatusDetector.refine(.offline(serial: "T")) {
            XCTFail("a listed tablet needs no cable lookup")
            return true
        }
        XCTAssertEqual(status, .offline(serial: "T"))
    }
}
