import XCTest
@testable import SideScreen

final class USBBridgeRepairTests: XCTestCase {
    func testRestoredTabletReportsReverseReestablishment() {
        let message = USBBridgeRepair.resultMessage(for: .connected(serial: "TABLET0001"))

        XCTAssertTrue(message.contains("TABLET0001"))
        XCTAssertTrue(message.contains("reverse tunnel"))
    }

    func testSeriallessConnectedStateStillReportsRestoration() {
        let message = USBBridgeRepair.resultMessage(for: .connected(serial: nil))

        XCTAssertTrue(message.contains("the tablet"))
    }

    func testNoTabletAfterRestartPointsAtCableAndUsbDebugging() {
        let message = USBBridgeRepair.resultMessage(for: .notDetected)

        XCTAssertTrue(message.contains("no tablet is visible"))
    }

    func testStillUnreachablePointsAtSquattedPort() {
        let message = USBBridgeRepair.resultMessage(for: .serverUnreachable)

        XCTAssertTrue(message.contains("5037"))
    }

    func testAuthorizationAndOfflineAfterRepairBlameTheTabletSide() {
        let authorized = USBBridgeRepair.resultMessage(for: .authorizationRequired(serial: "TABLET0001"))
        let offline = USBBridgeRepair.resultMessage(for: .offline(serial: "TABLET0001"))

        XCTAssertTrue(authorized.contains("Allow"))
        XCTAssertTrue(offline.contains("offline"))
    }
}