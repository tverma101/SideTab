import Foundation
import Network
import XCTest
@testable import SideScreen

final class HostIdleTests: XCTestCase {
    func testSleepAndSessionChangesCannotClearTheLock() {
        var state = HostIdlePolicy()
        XCTAssertFalse(state.isIdle)

        state.locked = true
        state.sleeping = true
        state.sessionInactive = true
        state.sleeping = false
        state.sessionInactive = false
        XCTAssertTrue(state.isIdle)

        state.locked = false
        XCTAssertFalse(state.isIdle)
    }

    func testUnlockDoesNotResumeWhileSystemIsAsleep() {
        var state = HostIdlePolicy(locked: true, sleeping: true)
        state.locked = false
        XCTAssertTrue(state.isIdle)
        state.sleeping = false
        XCTAssertFalse(state.isIdle)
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

        server.setHostLocked(true)
        server.sendFrame(Data([0x11]), timestamp: 0, isKeyframe: true)
        let idle = try await receive(1, from: client)
        XCTAssertEqual(idle, Data([17]))

        server.setHostLocked(false)
        server.sendFrame(Data([0x22]), timestamp: 0)
        server.sendFrame(Data([0x33]), timestamp: 0, isKeyframe: true)
        let resumed = try await receive(7, from: client)
        XCTAssertEqual(resumed, Data([18, 0, 0, 0, 0, 1, 0x33]))
    }

    func testOlderPeerClosesOnLockWithoutReceivingAnUnknownMessage() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }

        let configuration = try await receive(13, from: client)
        XCTAssertEqual(configuration.first, 1)
        server.setHostLocked(true)
        let remaining = try await receive(1, from: client)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testClientConnectingWhileLockedReceivesIdleBeforeVideo() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.setHostLocked(true)
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }
        client.send(content: Data([16]), completion: .contentProcessed { _ in })
        let configuration = try await receive(14, from: client)
        XCTAssertEqual(configuration.first, 1)
        XCTAssertEqual(configuration.last, 17)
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
        try await ScreenCapture.withBoundedTimeout(seconds: 3, description: "host idle test receive") {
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
