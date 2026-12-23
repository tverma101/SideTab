import Foundation
import Network
import XCTest
@testable import SideScreen

/// `hasControlConnection` is read from the main-actor status tick. It must
/// mirror the control socket state without a synchronous hop onto controlQueue.
final class ControlConnectionStateTests: XCTestCase {
    func testHasControlConnectionIsFalseBeforeStartAndAfterStop() {
        let server = StreamingServer(port: 0, controlPort: 0)
        XCTAssertFalse(server.hasControlConnection)
        server.start()
        XCTAssertFalse(server.hasControlConnection)
        server.stop()
        XCTAssertFalse(server.hasControlConnection)
    }

    func testHasControlConnectionTracksLoopbackControlSocket() async throws {
        var connectedServer: StreamingServer?
        var activeClient: NWConnection?
        for rawPort in 55_100...55_150 {
            guard let port = NWEndpoint.Port(rawValue: UInt16(rawPort)) else { continue }
            let server = StreamingServer(port: 0, controlPort: UInt16(rawPort))
            server.start()
            let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
            client.start(queue: .global())
            var connected = false
            for _ in 0..<20 where !connected {
                connected = server.hasControlConnection
                if !connected {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            if connected {
                connectedServer = server
                activeClient = client
                break
            }
            client.cancel()
            server.stop()
        }
        guard let server = connectedServer, let client = activeClient else {
            XCTFail("could not bind a loopback control listener")
            return
        }
        defer {
            client.cancel()
            server.stop()
        }
        XCTAssertTrue(server.hasControlConnection)

        client.cancel()
        var disconnected = false
        for _ in 0..<200 where !disconnected {
            disconnected = !server.hasControlConnection
            if !disconnected {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        XCTAssertTrue(disconnected)
    }
}
