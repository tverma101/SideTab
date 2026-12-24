import Network
import XCTest
@testable import SideScreen

final class WirelessRequestPolicyTests: XCTestCase {
    private func decide(
        enabled: Bool = true,
        consented: Bool = true,
        paired: Bool = true,
        connected: Bool = false,
        since: Duration? = nil
    ) -> Bool {
        WirelessRequestPolicy.shouldSwitchToWireless(
            enabled: enabled, consented: consented, hasPairedDevice: paired,
            clientConnected: connected, sinceExplicitUSBChoice: since
        )
    }

    func testFollowsAPairedTabletWhenNothingIsConnected() {
        XCTAssertTrue(decide())
    }

    func testNeverInterruptsALiveSessionOrIgnoresTheSetting() {
        XCTAssertFalse(decide(connected: true))
        XCTAssertFalse(decide(enabled: false))
        XCTAssertFalse(decide(paired: false))
    }

    func testUnconsentedHostNeverSwitchesToUnencryptedWireless() {
        XCTAssertFalse(decide(consented: false))
        XCTAssertFalse(decide(enabled: true, consented: false))
    }

    func testAFreshUSBChoiceOnTheMacWins() {
        XCTAssertFalse(decide(since: .seconds(5)))
        XCTAssertTrue(decide(since: WirelessRequestPolicy.explicitUSBChoiceHold))
    }

    func testStartupModeResolution() {
        XCTAssertEqual(StartupMode.lastUsed.resolved(lastUsed: .wireless), .wireless)
        XCTAssertEqual(StartupMode.usb.resolved(lastUsed: .wireless), .usb)
        XCTAssertEqual(StartupMode.wireless.resolved(lastUsed: .usb), .wireless)
    }
}

/// The Mac used to close a Wi-Fi client without a word while in USB mode.
final class USBModeWirelessRequestTests: XCTestCase {
    private let token = Data(repeating: 7, count: 32)

    private func makeServer() -> StreamingServer {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.isLocalEndpoint = { _ in false }
        server.usbModeWirelessToken = token
        return server
    }

    private func request(token: Data) -> Data {
        Data(HandshakeCodec.requestMagic) + token + Data([4]) + Data("Tab8".utf8)
    }

    func testPairedTabletIsToldTheMacIsSwitching() async throws {
        let server = makeServer()
        server.onWirelessRequestInUSBMode = { name, reply in
            XCTAssertEqual(name, "Tab8")
            reply(true)
        }
        server.onWirelessClientPaired = { _, _ in XCTFail("USB mode must not admit a wireless session") }
        server.start()
        defer { server.stop() }
        let reply = try await exchange(request(token: token), with: server)
        XCTAssertEqual(reply, HandshakeCodec.encodeResponse(status: .hostSwitchingToWireless))
        XCTAssertFalse(server.currentSessionSnapshot().live)
    }

    func testPairedTabletIsToldTheMacStaysOnUSB() async throws {
        let server = makeServer()
        server.onWirelessRequestInUSBMode = { _, reply in reply(false) }
        server.start()
        defer { server.stop() }
        let reply = try await exchange(request(token: token), with: server)
        XCTAssertEqual(reply, HandshakeCodec.encodeResponse(status: .hostInUSBMode))
    }

    func testWrongTokenNeverReachesTheHost() async throws {
        let server = makeServer()
        server.onWirelessRequestInUSBMode = { _, _ in XCTFail("unauthenticated request reached the host") }
        server.start()
        defer { server.stop() }
        let reply = try await exchange(request(token: Data(repeating: 9, count: 32)), with: server)
        XCTAssertEqual(reply, HandshakeCodec.encodeResponse(status: .invalidToken))
    }

    func testUnpairedMacStillClosesWithoutAnswering() async throws {
        let server = makeServer()
        server.usbModeWirelessToken = nil
        server.start()
        defer { server.stop() }
        let reply = try await exchange(request(token: token), with: server)
        XCTAssertTrue(reply.isEmpty)
    }

    func testTokenRotationWhileRequestIsInFlightRejectsTheOldToken() async throws {
        let server = makeServer()
        server.onWirelessRequestInUSBMode = { _, _ in XCTFail("rotated token reached the host") }
        server.start()
        defer { server.stop() }
        for _ in 0..<200 where (server.boundVideoPort ?? .any) == .any {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let port = try XCTUnwrap(server.boundVideoPort)
        let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        defer { client.cancel() }
        client.start(queue: .global())
        // Let the accepted USB-mode connection capture its auth generation.
        for _ in 0..<200 {
            if case .ready = client.state { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        server.usbModeWirelessToken = Data(repeating: 8, count: 32)
        client.send(content: request(token: token), completion: .contentProcessed { _ in })
        let reply = try await ScreenCapture.withBoundedTimeout(seconds: 5, description: "rotated handshake reply") {
            await withCheckedContinuation { continuation in
                client.receive(minimumIncompleteLength: 5, maximumLength: 5) { data, _, _, _ in
                    continuation.resume(returning: data ?? Data())
                }
            }
        }
        XCTAssertEqual(reply, HandshakeCodec.encodeResponse(status: .invalidToken))
    }

    private func exchange(_ request: Data, with server: StreamingServer) async throws -> Data {
        for _ in 0..<200 where (server.boundVideoPort ?? .any) == .any {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let port = try XCTUnwrap(server.boundVideoPort)
        let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        defer { client.cancel() }
        client.start(queue: .global())
        client.send(content: request, completion: .contentProcessed { _ in })
        return try await ScreenCapture.withBoundedTimeout(seconds: 5, description: "handshake reply") {
            await withCheckedContinuation { continuation in
                client.receive(minimumIncompleteLength: 5, maximumLength: 5) { data, _, _, _ in
                    continuation.resume(returning: data ?? Data())
                }
            }
        }
    }
}
