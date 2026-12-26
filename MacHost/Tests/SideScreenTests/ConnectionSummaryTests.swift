import XCTest
@testable import SideScreen

final class ConnectionSummaryTests: XCTestCase {
    private func summary(
        mode: ConnectionMode = .usb,
        running: Bool = true,
        connected: Bool = false,
        usb: ADBUSBDeviceStatus = .notDetected,
        reverse: Bool = false,
        address: String? = "192.168.1.2",
        notice: String? = nil
    ) -> ConnectionSummary {
        ConnectionSummary(
            mode: mode, isStarting: false, isRunning: running, clientConnected: connected, deviceName: nil,
            adbInstalled: true, usbStatus: usb, reverseConfigured: reverse, repairInFlight: false,
            listeningAddress: address, notice: notice
        )
    }

    func testRepairIsOfferedOnlyWhenRestartingADBHelps() {
        XCTAssertTrue(summary(usb: .attachedButUnlisted).offersRepair)
        XCTAssertTrue(summary(usb: .serverUnreachable).offersRepair)
        XCTAssertFalse(summary(usb: .notDetected).offersRepair)
        XCTAssertFalse(summary(usb: .authorizationRequired(serial: "T")).offersRepair)
        XCTAssertFalse(summary(mode: .wireless, usb: .attachedButUnlisted).offersRepair)
        XCTAssertFalse(summary(connected: true, usb: .attachedButUnlisted).offersRepair)
    }

    func testWirelessWithoutAnAddressNeedsAttention() {
        XCTAssertEqual(summary(mode: .wireless, address: nil).tone, .attention)
        XCTAssertEqual(summary(mode: .wireless).tone, .waiting)
    }

    func testAutomaticSwitchIsExplained() {
        let notice = "Switched to Wireless because Tab asked for Wi-Fi."
        XCTAssertEqual(summary(mode: .wireless, notice: notice).detail, notice)
        XCTAssertEqual(summary(mode: .wireless, connected: true, notice: notice).detail, notice)
    }

    func testStoppedServerIsNotReportedAsWaiting() {
        XCTAssertEqual(summary(running: false).tone, .idle)
    }
}
