import Foundation
import Network
import os
import XCTest
@testable import SideScreen

final class DisplaySleepWireTests: XCTestCase {
    func testOccupiedVideoPortReportsListenerFailure() async throws {
        let primary = StreamingServer(port: 0, controlPort: 0)
        primary.start()
        defer { primary.stop() }
        let client = try await connect(to: primary)
        defer { client.cancel() }
        _ = try await receive(13, from: client)
        let occupiedPort = try XCTUnwrap(primary.boundVideoPort)

        let duplicate = StreamingServer(port: occupiedPort.rawValue, controlPort: occupiedPort.rawValue)
        let failed = expectation(description: "occupied port reported to the app")
        duplicate.onVideoListenerFailure = { error in
            XCTAssertEqual(error as? NWError, .posix(.EADDRINUSE))
            failed.fulfill()
        }
        duplicate.start()
        defer { duplicate.stop() }
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertFalse(duplicate.currentSessionSnapshot().live)
    }

    func testSleepAndWakeOrderOnCapableConnection() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }
        let client = try await connect(to: server)
        defer { client.cancel() }
        client.send(content: Data([16]), completion: .contentProcessed { _ in })

        let config = try await receive(13, from: client)
        XCTAssertEqual(config.first, 1)
        client.send(content: Data([4, 0, 0, 0, 0, 0, 0, 0, 0]), completion: .contentProcessed { _ in })
        let pong = try await receive(9, from: client)
        XCTAssertEqual(pong, Data([5, 0, 0, 0, 0, 0, 0, 0, 0]))

        var live = false
        for _ in 0..<100 where !live {
            live = server.currentSessionSnapshot().live
            if !live {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        XCTAssertTrue(live)

        let beforeSleep = WirelessTransportPressure.currentGeneration
        server.setDisplaySleeping(true)
        server.sendFrame(Data([0x11]), timestamp: 0, isKeyframe: true, transportGeneration: beforeSleep)
        let idle = try await receive(1, from: client)
        XCTAssertEqual(idle, Data([17]))
        server.setDisplaySleeping(false)
        // setDisplaySleeping hops to frameQueue asynchronously, so the wake
        // lands a moment after the call returns. The wake block retires the
        // old pressure generation and then resets a new one, so poll for a
        // *stable* generation (unchanged across a grace interval) rather
        // than the first change — the first bump is the retire, and using
        // it would reserve against a budget activated under the next value.
        var afterWake = beforeSleep
        for _ in 0..<200 {
            let observed = WirelessTransportPressure.currentGeneration
            try await Task.sleep(nanoseconds: 5_000_000)
            if observed != beforeSleep, WirelessTransportPressure.currentGeneration == observed {
                afterWake = observed
                break
            }
            afterWake = observed
        }
        XCTAssertNotEqual(beforeSleep, afterWake)
        // Let the wake block finish publishing its budget before sending, so
        // the reserve below cannot race the tail of the same block.
        try await Task.sleep(nanoseconds: 20_000_000)
        server.sendFrame(Data([0x22]), timestamp: 0, isKeyframe: true, transportGeneration: beforeSleep)
        server.sendFrame(Data([0x33]), timestamp: 0, isKeyframe: false, transportGeneration: afterWake)
        server.sendFrame(Data([0x44]), timestamp: 0, isKeyframe: true, transportGeneration: afterWake)
        let resumed = try await receive(7, from: client)
        XCTAssertEqual(resumed, Data([18, 0, 0, 0, 0, 1, 0x44]))
        // Check after the new chain is established: a stale marker at this
        // point would suppress the next dependent frame, not just be masked by the wake IDR.
        server.sendFrame(Data(count: StreamingServer.maxFrameBytes + 1), timestamp: 0, isKeyframe: false, transportGeneration: beforeSleep)
        server.sendFrame(Data([0x55]), timestamp: 0, isKeyframe: false, transportGeneration: afterWake)
        let dependent = try await receive(6, from: client)
        XCTAssertEqual(dependent, Data([0, 0, 0, 0, 1, 0x55]))
    }

    func testOversizedReferenceIsNotSentAndBlocksDependentFramesUntilSync() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let reduced = expectation(description: "oversized frame requests bitrate fallback")
        let recovery = expectation(description: "stationary stream requests a fresh IDR")
        server.start()
        defer { server.stop() }
        let client = try await connect(to: server)
        defer { client.cancel() }
        client.send(content: Data([4, 0, 0, 0, 0, 0, 0, 0, 0]), completion: .contentProcessed { _ in })
        _ = try await receive(13, from: client)
        _ = try await receive(9, from: client)

        var live = false
        for _ in 0..<100 where !live {
            live = server.currentSessionSnapshot().live
            if !live {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        XCTAssertTrue(live)

        let generation = WirelessTransportPressure.currentGeneration
        server.sendFrame(Data([0x11]), timestamp: 0, isKeyframe: true, transportGeneration: generation)
        let initial = try await receive(6, from: client)
        XCTAssertEqual(initial, Data([0, 0, 0, 0, 1, 0x11]))
        server.onOversizedFrame = { token in
            XCTAssertEqual(token, generation)
            reduced.fulfill()
        }
        server.onKeyframeRequested = { force in
            XCTAssertTrue(force)
            recovery.fulfill()
        }
        server.sendFrame(Data(count: StreamingServer.maxFrameBytes + 1), timestamp: 0, isKeyframe: false, transportGeneration: generation)
        server.sendFrame(Data([0x22]), timestamp: 0, isKeyframe: false, transportGeneration: generation)
        await fulfillment(of: [reduced, recovery], timeout: 2)
        server.sendFrame(Data([0x33]), timestamp: 0, isKeyframe: true, transportGeneration: generation)
        server.sendFrame(Data([0x44]), timestamp: 0, isKeyframe: false, transportGeneration: generation)
        let after = try await receive(12, from: client)
        XCTAssertEqual(after, Data([0, 0, 0, 0, 1, 0x33, 0, 0, 0, 0, 1, 0x44]))
    }

    func testLegacyPeerReceivesNoUnknownStateMessage() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.setDisplaySleeping(true)
        server.start()
        defer { server.stop() }
        let client = try await connect(to: server)
        defer { client.cancel() }
        let config = try await receive(13, from: client)
        XCTAssertEqual(config.first, 1)
        let eof = try await receive(1, from: client)
        XCTAssertTrue(eof.isEmpty)
    }

    func testLateCapabilityWhileAsleepReceivesIdleBeforeAnyVideo() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.setDisplaySleeping(true)
        server.start()
        defer { server.stop() }
        let client = try await connect(to: server)
        defer { client.cancel() }
        let config = try await receive(13, from: client)
        XCTAssertEqual(config.first, 1)
        client.send(content: Data([16]), completion: .contentProcessed { _ in })
        let idle = try await receive(1, from: client)
        XCTAssertEqual(idle, Data([17]))
    }

    func testTouchIsIgnoredDuringDisplaySleepButPingsAndWakeInputStillWork() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let awakeInput = expectation(description: "awake touch")
        let idleInput = expectation(description: "standby touch must not reach the host")
        idleInput.isInverted = true
        server.onTouchEvent = { x, _, _, _, _, _ in
            if x == 0.5 { idleInput.fulfill() } else { awakeInput.fulfill() }
        }
        server.start()
        defer { server.stop() }
        let client = try await connect(to: server)
        defer { client.cancel() }
        client.send(content: Data([16]), completion: .contentProcessed { _ in })
        _ = try await receive(13, from: client)

        server.setDisplaySleeping(true)
        let idle = try await receive(1, from: client)
        XCTAssertEqual(idle, Data([17]))
        let ping: [UInt8] = [4, 0, 0, 0, 0, 0, 0, 0, 0]
        client.send(content: touchPacket(x: 0.5) + Data(ping), completion: .contentProcessed { _ in })
        let pong = try await receive(9, from: client)
        XCTAssertEqual(pong, Data([5, 0, 0, 0, 0, 0, 0, 0, 0]))

        server.setDisplaySleeping(false)
        let active = try await receive(1, from: client)
        XCTAssertEqual(active, Data([18]))
        client.send(content: touchPacket(x: 0.25), completion: .contentProcessed { _ in })
        await fulfillment(of: [awakeInput, idleInput], timeout: 1)
    }

    func testPhysicalUSBRemovalClosesSleepingClientAndCannotCloseReplacement() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let disconnected = expectation(description: "physical USB disconnect")
        server.onClientDisconnected = { _, reason in
            if reason == .usbRemoved { disconnected.fulfill() }
        }
        server.start()
        defer { server.stop() }
        let first = try await connect(to: server)
        defer { first.cancel() }
        let hello = Data([16])
        let ping = Data([4, 0, 0, 0, 0, 0, 0, 0, 0])
        let pong = Data([5, 0, 0, 0, 0, 0, 0, 0, 0])
        first.send(content: hello, completion: .contentProcessed { _ in })
        _ = try await receive(13, from: first)
        first.send(content: ping, completion: .contentProcessed { _ in })
        let firstPong = try await receive(9, from: first)
        XCTAssertEqual(firstPong, pong)
        server.setDisplaySleeping(true)
        let firstIdle = try await receive(1, from: first)
        XCTAssertEqual(firstIdle, Data([17]))
        let snapshot = server.currentSessionSnapshot()
        let removed = StreamingServer.SessionEvent(
            serverID: snapshot.serverID, sessionGeneration: snapshot.generation, clientHost: "127.0.0.1"
        )
        XCTAssertEqual(server.currentSessionEvent(), removed)
        server.disconnectClientForTransportLoss(expected: removed)
        let eof = try await receive(1, from: first)
        XCTAssertTrue(eof.isEmpty)
        await fulfillment(of: [disconnected], timeout: 2)
        XCTAssertFalse(server.currentSessionSnapshot().live)

        let replacement = try await connect(to: server)
        defer { replacement.cancel() }
        replacement.send(content: hello, completion: .contentProcessed { _ in })
        _ = try await receive(13, from: replacement)
        let replacementIdle = try await receive(1, from: replacement)
        XCTAssertEqual(replacementIdle, Data([17]))
        replacement.send(content: ping, completion: .contentProcessed { _ in })
        let readyPong = try await receive(9, from: replacement)
        XCTAssertEqual(readyPong, pong)
        XCTAssertTrue(server.currentSessionSnapshot().live)
        XCTAssertNotEqual(server.currentSessionEvent(), removed)
        server.disconnectClientForTransportLoss(expected: removed)
        replacement.send(content: ping, completion: .contentProcessed { _ in })
        let replacementPong = try await receive(9, from: replacement)
        XCTAssertEqual(replacementPong, pong)
    }

    func testStylusAckIsReSentOnReconnect() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.start()
        defer { server.stop() }

        for _ in 0..<2 {
            let client = try await connect(to: server)
            defer { client.cancel() }
            _ = try await receive(13, from: client)
            client.send(content: Data([WireMessage.clientSupportsStylus]), completion: .contentProcessed { _ in })
            let ack = try await receive(1, from: client)
            XCTAssertEqual(ack, Data([WireMessage.serverSupportsStylus]))
            client.cancel()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testAdvertisedServiceIncludesControlPortTXTRecord() {
        let server = StreamingServer(port: 54321, controlPort: 54329)
        let service = server.advertisedService(name: "test-host")
        XCTAssertEqual(service.name, "test-host")
        XCTAssertEqual(service.type, WirelessServiceIdentity.serviceType)
        XCTAssertTrue(service.noAutoRename)
        XCTAssertEqual(service.txtRecordObject?["c"], "54329")
    }

    func testSessionTimeoutClosesClientAndKeepsListenerReadyForReconnect() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let timedOut = expectation(description: "session timed out")
        server.onClientDisconnected = { _, reason in
            if reason == .timedOut { timedOut.fulfill() }
        }
        server.start()
        defer { server.stop() }

        let first = try await connect(to: server)
        defer { first.cancel() }
        _ = try await receive(13, from: first)
        XCTAssertTrue(server.currentSessionSnapshot().live)

        server.checkSessionLifetimeForTesting(now: .now + SessionLifetimePolicy.defaultDisconnectTimeout + .seconds(1))
        let eof = try await receive(1, from: first)
        XCTAssertTrue(eof.isEmpty)
        await fulfillment(of: [timedOut], timeout: 2)
        XCTAssertFalse(server.currentSessionSnapshot().live)

        // Listener remains up so a fresh client can reconnect cleanly.
        let replacement = try await connect(to: server)
        defer { replacement.cancel() }
        _ = try await receive(13, from: replacement)
        XCTAssertTrue(server.currentSessionSnapshot().live)
    }

    func testCoalescedCapabilityPreamblePublishesSingleDisplayConfigWithMetadata() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let codecNegotiations = OSAllocatedUnfairLock(initialState: 0)
        let connected = expectation(description: "client connected")
        server.onCodecNegotiated = { _ in
            codecNegotiations.withLock { $0 += 1 }
        }
        server.onClientConnected = { _ in
            connected.fulfill()
        }
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }

        // Exact 8-byte preamble Android sends in one TCP write:
        // hostIdle (16), decoderLimits 8192x8192 (15 + 4 bytes), stylus (12), metadata (8).
        let preamble = Data([
            WireMessage.clientSupportsHostIdle,
            WireMessage.clientDecoderLimits, 0xC0, 0x80, 0xC0, 0x80,
            WireMessage.clientSupportsStylus,
            WireMessage.clientSupportsFrameMetadata,
        ])
        client.send(content: preamble, completion: .contentProcessed { _ in })

        // Expect: stylus ack (1B) + a single displayConfig (13B).
        let startup = try await receive(1 + 13, from: client)
        XCTAssertEqual(startup[0], WireMessage.serverSupportsStylus)
        XCTAssertEqual(startup[1], WireMessage.displayConfig)

        // Follow with a ping; receiving pong immediately proves no duplicate
        // displayConfig was emitted after the first startup publish.
        let ping = Data([WireMessage.ping, 1, 2, 3, 4, 5, 6, 7, 8])
        client.send(content: ping, completion: .contentProcessed { _ in })
        let pong = try await receive(9, from: client)
        XCTAssertEqual(pong[0], WireMessage.pong)
        XCTAssertEqual(Array(pong[1..<9]), [1, 2, 3, 4, 5, 6, 7, 8])
        await fulfillment(of: [connected], timeout: 2)
        XCTAssertEqual(codecNegotiations.withLock { $0 }, 1)

        let generation = WirelessTransportPressure.currentGeneration
        server.sendFrame(Data([0xAA]), timestamp: 1234, isKeyframe: true, transportGeneration: generation)
        // Metadata frame header: 1B type (6) + 4B size + 1B flags + 8B timestamp + 1B payload = 15B.
        let frame = try await receive(15, from: client)
        XCTAssertEqual(frame[0], WireMessage.videoFrameWithMetadata)
        XCTAssertEqual(frame[14], 0xAA)
    }

    func testCoalescedAvcOnlyPreambleNegotiatesH264Once() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let negotiated = OSAllocatedUnfairLock<[StreamCodec]>(initialState: [])
        server.onCodecNegotiated = { codec in
            negotiated.withLock { $0.append(codec) }
        }
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }

        let preamble = Data([
            WireMessage.clientSupportsHostIdle,
            WireMessage.clientAvcOnly,
            WireMessage.clientDecoderLimits, 0xC0, 0x80, 0xC0, 0x80,
            WireMessage.clientSupportsFrameMetadata,
        ])
        client.send(content: preamble, completion: .contentProcessed { _ in })

        // Expect: codecSelected(H.264) (2B) + a single displayConfig (13B).
        let startup = try await receive(2 + 13, from: client)
        XCTAssertEqual(startup[0], WireMessage.codecSelected)
        XCTAssertEqual(startup[1], StreamCodec.h264.wireId)
        XCTAssertEqual(startup[2], WireMessage.displayConfig)

        let ping = Data([WireMessage.ping, 9, 8, 7, 6, 5, 4, 3, 2])
        client.send(content: ping, completion: .contentProcessed { _ in })
        let pong = try await receive(9, from: client)
        XCTAssertEqual(pong[0], WireMessage.pong)
        XCTAssertEqual(Array(pong[1..<9]), [9, 8, 7, 6, 5, 4, 3, 2])
        XCTAssertEqual(negotiated.withLock { $0 }, [.h264])
    }

    func testCoalescedRefreshRatePreambleSendsHostRefreshRateBeforeDisplayConfig() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.setHostRefreshRate(60)
        server.start()
        defer { server.stop() }

        let client = try await connect(to: server)
        defer { client.cancel() }

        let preamble = Data([
            WireMessage.clientSupportsHostIdle,
            WireMessage.clientDecoderLimits, 0xC0, 0x80, 0xC0, 0x80,
            WireMessage.clientSupportsStylus,
            WireMessage.clientSupportsFrameMetadata,
            WireMessage.clientSupportsRefreshRate,
        ])
        client.send(content: preamble, completion: .contentProcessed { _ in })

        // Expect: stylus ack (1B) + hostRefreshRate 60Hz (3B) + displayConfig (13B).
        let startup = try await receive(1 + 3 + 13, from: client)
        XCTAssertEqual(startup[0], WireMessage.serverSupportsStylus)
        XCTAssertEqual(Array(startup[1..<4]), [WireMessage.hostRefreshRate, 0x00, 0x3C])
        XCTAssertEqual(startup[4], WireMessage.displayConfig)
    }

    func testLateRefreshRateAdvertDynamicUpdateAndLegacyReconnect() async throws {
        let server = StreamingServer(port: 0, controlPort: 0)
        let negotiations = OSAllocatedUnfairLock(initialState: 0)
        let connectedCount = OSAllocatedUnfairLock(initialState: 0)
        server.onCodecNegotiated = { _ in negotiations.withLock { $0 += 1 } }
        server.onClientConnected = { _ in connectedCount.withLock { $0 += 1 } }
        server.setHostRefreshRate(60)
        server.start()
        defer { server.stop() }

        // 1. Client connects without tag 19: must not receive tag 20.
        let client1 = try await connect(to: server)
        let legacyPreamble = Data([
            WireMessage.clientSupportsHostIdle,
            WireMessage.clientDecoderLimits, 0xC0, 0x80, 0xC0, 0x80,
            WireMessage.clientSupportsStylus,
            WireMessage.clientSupportsFrameMetadata,
        ])
        client1.send(content: legacyPreamble, completion: .contentProcessed { _ in })
        let startup1 = try await receive(1 + 13, from: client1)
        XCTAssertEqual(startup1[0], WireMessage.serverSupportsStylus)
        XCTAssertEqual(startup1[1], WireMessage.displayConfig)

        // 2. Late standalone tag 19 sends only hostRefreshRate (no duplicate displayConfig / negotiation).
        // Because `ping` emits `pong` inside the loop while deferred startup runs at loop exit,
        // verify tag 19 emits hostRefreshRate (3B) and a following ping replies with pong immediately.
        let lateAdvert = Data([WireMessage.clientSupportsRefreshRate, WireMessage.ping, 1, 2, 3, 4, 5, 6, 7, 8])
        client1.send(content: lateAdvert, completion: .contentProcessed { _ in })
        let lateReply = try await receive(9 + 3, from: client1)
        XCTAssertEqual(lateReply[0], WireMessage.pong)
        XCTAssertEqual(Array(lateReply[9..<12]), [WireMessage.hostRefreshRate, 0x00, 0x3C])
        XCTAssertEqual(negotiations.withLock { $0 }, 1)
        XCTAssertEqual(connectedCount.withLock { $0 }, 1)

        // 3. Dynamic rate update sends new tag 20 to the opted-in client.
        server.setHostRefreshRate(120)
        let dynamicRate = try await receive(3, from: client1)
        XCTAssertEqual(Array(dynamicRate), [WireMessage.hostRefreshRate, 0x00, 0x78])

        // 4. Reconnect with a legacy client (no tag 19): capability must reset so tag 20 is never sent.
        client1.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)

        let client2 = try await connect(to: server)
        defer { client2.cancel() }
        client2.send(content: legacyPreamble, completion: .contentProcessed { _ in })
        let startup2 = try await receive(1 + 13, from: client2)
        XCTAssertEqual(startup2[0], WireMessage.serverSupportsStylus)
        XCTAssertEqual(startup2[1], WireMessage.displayConfig)
        let ping2 = Data([WireMessage.ping, 9, 8, 7, 6, 5, 4, 3, 2])
        client2.send(content: ping2, completion: .contentProcessed { _ in })
        let pong2 = try await receive(9, from: client2)
        XCTAssertEqual(pong2[0], WireMessage.pong)
        XCTAssertEqual(Array(pong2[1..<9]), [9, 8, 7, 6, 5, 4, 3, 2])
    }

    private func touchPacket(x: Float) -> Data {
        var result = Data([2, 1])
        for value in [x.bitPattern, Float(0.5).bitPattern, UInt32(0)] {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { result.append(contentsOf: $0) }
        }
        return result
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
        try await ScreenCapture.withBoundedTimeout(seconds: 3, description: "display sleep test receive") {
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
