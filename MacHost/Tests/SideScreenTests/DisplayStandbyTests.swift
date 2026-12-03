import Foundation
import Network
import XCTest
@testable import SideScreen

final class DisplayStandbyTests: XCTestCase {
    func testCornerDwellsOncePerVisitAndCancelsWhenPointerLeaves() {
        var visit = StandbyCornerVisit.outside
        XCTAssertTrue(visit.pointerMoved(inside: true))
        XCTAssertFalse(visit.pointerMoved(inside: true))
        XCTAssertFalse(visit.pointerMoved(inside: false))
        XCTAssertFalse(visit.finishDwell(inside: false))

        XCTAssertTrue(visit.pointerMoved(inside: true))
        XCTAssertTrue(visit.finishDwell(inside: true))
        XCTAssertFalse(visit.pointerMoved(inside: true))
        XCTAssertFalse(visit.finishDwell(inside: true))
        XCTAssertFalse(visit.pointerMoved(inside: false))
        XCTAssertTrue(visit.pointerMoved(inside: true))
        XCTAssertTrue(visit.finishDwell(inside: true))
    }

    func testCornersAreBoundToTheSelectedDisplay() {
        let screen = CGRect(x: -1440, y: 100, width: 1440, height: 900)
        XCTAssertTrue(StandbyCorner.topLeft.contains(CGPoint(x: -1440, y: 1000), in: screen))
        XCTAssertTrue(StandbyCorner.topRight.contains(CGPoint(x: -1, y: 1000), in: screen))
        XCTAssertTrue(StandbyCorner.bottomLeft.contains(CGPoint(x: -1440, y: 100), in: screen))
        XCTAssertTrue(StandbyCorner.bottomRight.contains(CGPoint(x: -1, y: 100), in: screen))
        XCTAssertFalse(StandbyCorner.topRight.contains(CGPoint(x: 0, y: 1000), in: screen))
        XCTAssertFalse(StandbyCorner.topRight.contains(CGPoint(x: -8, y: 1000), in: screen))
        XCTAssertFalse(StandbyCorner.off.contains(CGPoint(x: -1440, y: 1000), in: screen))
    }

    func testConnectedPeerReceivesIdleThenAnActiveStateAndAFreshKeyframe() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }
        client.send(content: Data([16]), completion: .contentProcessed { _ in })

        let configuration = try await receive(14, from: client)
        XCTAssertEqual(configuration.first, 1)  // display config
        XCTAssertEqual(configuration.last, 18)  // active

        XCTAssertTrue(server.setStandby(true))
        server.sendFrame(Data([0x11]), timestamp: 0, isKeyframe: true)
        let idle = try await receive(1, from: client)
        XCTAssertEqual(idle, Data([17]))

        XCTAssertTrue(server.setStandby(false))
        server.sendFrame(Data([0x22]), timestamp: 0)
        server.sendFrame(Data([0x33]), timestamp: 0, isKeyframe: true)
        let resumed = try await receive(7, from: client)
        XCTAssertEqual(resumed, Data([18, 0, 0, 0, 0, 1, 0x33]))
    }

    func testOlderPeerKeepsStreamingWhenStandbyIsUnavailable() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }

        let configuration = try await receive(13, from: client)
        XCTAssertEqual(configuration.first, 1)
        XCTAssertFalse(server.canEnterStandby)
        XCTAssertFalse(server.setStandby(true))
        server.sendFrame(Data([0x33]), timestamp: 0, isKeyframe: true)
        let frame = try await receive(6, from: client)
        XCTAssertEqual(frame, Data([0, 0, 0, 0, 1, 0x33]))
    }

    func testReplacementClientConnectingDuringStandbyReceivesIdleBeforeVideo() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }

        let firstClient = try await connect(to: server)
        defer { firstClient.cancel() }
        firstClient.send(content: Data([16]), completion: .contentProcessed { _ in })
        _ = try await receive(14, from: firstClient)
        XCTAssertTrue(server.setStandby(true))

        let client = try await connect(to: server)
        defer { client.cancel() }
        client.send(content: Data([16]), completion: .contentProcessed { _ in })
        let configuration = try await receive(14, from: client)
        XCTAssertEqual(configuration.first, 1)
        XCTAssertEqual(configuration.last, 17)
    }


    func testDelayedIdleCapabilityInStandbyReceivesCurrentStateInsteadOfDisconnect() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }

        XCTAssertTrue(server.setStandby(true, disconnectUnsupported: true))

        let client = try await connect(to: server)
        defer { client.cancel() }
        // Let the 250 ms startup fallback publish before the capability byte.
        // The standby grace must treat missing support as unknown rather than
        // immediately cancelling this capable client as a legacy peer.
        let configuration = try await receive(13, from: client)
        XCTAssertEqual(configuration.first, 1)
        client.send(content: Data([16]), completion: .contentProcessed { _ in })
        let idle = try await receive(1, from: client)
        XCTAssertEqual(idle, Data([17]))
    }

    private func connect(to server: StreamingServer) async throws -> NWConnection {
        for _ in 0..<100 {
            if let port = server.boundVideoPort, port != .any {
                let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
                client.start(queue: .global())
                return client
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw TestError.bindTimedOut
    }

    private func receive(_ bytes: Int, from client: NWConnection) async throws -> Data {
        try await ScreenCapture.withBoundedTimeout(seconds: 3, description: "standby test receive") {
            try await withCheckedThrowingContinuation { continuation in
                client.receive(minimumIncompleteLength: bytes, maximumLength: bytes) { data, _, complete, error in
                    if let error, !(error == .posix(.ECONNRESET) && data == nil) {
                        continuation.resume(throwing: error)
                    } else if let data {
                        continuation.resume(returning: data)
                    } else if complete || error == .posix(.ECONNRESET) {
                        continuation.resume(returning: Data())
                    } else {
                        continuation.resume(throwing: TestError.missingPacket)
                    }
                }
            }
        }
    }

    private enum TestError: Error {
        case bindTimedOut
        case missingPacket
    }
}
