import XCTest
@testable import SideScreen

final class WirelessTransportPressureTests: XCTestCase {
    func testWirelessBackpressuresAtTwoOutstandingSends() {
        let generation = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: generation)
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding)

        WirelessTransportPressure.beginSend(generation: generation)
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding)

        WirelessTransportPressure.beginSend(generation: generation)
        XCTAssertTrue(WirelessTransportPressure.shouldPauseEncoding)

        WirelessTransportPressure.completeSend(generation: generation, sendStartedNs: 0)
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding)
    }

    func testWirelessBackpressuresWhenEncodedBytesReachBudget() {
        let generation = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: generation)

        WirelessTransportPressure.beginSend(
            generation: generation,
            bytes: WirelessFreshnessPolicy.maxSenderInFlightBytes
        )

        let snapshot = WirelessTransportPressure.snapshotForTest()
        XCTAssertEqual(WirelessFreshnessPolicy.maxSenderInFlightBytes, snapshot.bytesInFlight)
        XCTAssertTrue(WirelessTransportPressure.shouldPauseEncoding)

        WirelessTransportPressure.completeSend(
            generation: generation,
            bytes: WirelessFreshnessPolicy.maxSenderInFlightBytes,
            sendStartedNs: 0
        )
        XCTAssertEqual(0, WirelessTransportPressure.snapshotForTest().bytesInFlight)
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding)
    }

    func testHighTcpQueuedBacklogCreatesOnlyBoundedPause() {
        let generation = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: generation)
        let now: UInt64 = 1_000_000_000

        // availableSendBuffer reports queued bytes waiting for ACK.
        // 200 KB queued > 64 KB frame + 64 KB headroom triggers bounded pause.
        WirelessTransportPressure.observeSendBuffer(
            generation: generation,
            availableBytes: 200 * 1024,
            frameBytes: 64 * 1024,
            nowNs: now
        )

        XCTAssertTrue(WirelessTransportPressure.shouldPauseEncoding(at: now + 1))
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding(at: now + 20_000_000))
    }

    func testDrainedTcpSendBufferDoesNotThrottleHealthyRoute() {
        let generation = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: generation)
        let now: UInt64 = 1_500_000_000

        // Zero queued bytes means the send buffer is completely drained.
        WirelessTransportPressure.observeSendBuffer(
            generation: generation,
            availableBytes: 0,
            frameBytes: 64 * 1024,
            nowNs: now
        )

        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding(at: now + 1))
    }

    func testDrainedTcpSendBufferReleasesOlderBufferPauseImmediately() {
        let generation = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: generation)
        let now: UInt64 = 2_000_000_000

        WirelessTransportPressure.observeSendBuffer(
            generation: generation,
            availableBytes: 200 * 1024,
            frameBytes: 48 * 1024,
            nowNs: now
        )
        XCTAssertTrue(WirelessTransportPressure.shouldPauseEncoding(at: now + 1))

        WirelessTransportPressure.observeSendBuffer(
            generation: generation,
            availableBytes: 0,
            frameBytes: 48 * 1024,
            nowNs: now + 2
        )
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding(at: now + 3))
    }

    func testUsbIgnoresBothSubmissionAndSendBufferPressure() {
        let generation = WirelessTransportPressure.reset(wireless: false)
        WirelessTransportPressure.setReady(generation: generation)
        WirelessTransportPressure.beginSend(generation: generation)
        WirelessTransportPressure.beginSend(generation: generation)
        WirelessTransportPressure.beginSend(generation: generation)
        WirelessTransportPressure.observeSendBuffer(
            generation: generation,
            availableBytes: 2_000_000,
            frameBytes: 1_000_000,
            nowNs: 100
        )
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding(at: 101))
    }

    func testLateCompletionAndBufferSampleCannotAlterReplacementGeneration() {
        let oldGeneration = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: oldGeneration)
        WirelessTransportPressure.beginSend(generation: oldGeneration)
        WirelessTransportPressure.beginSend(generation: oldGeneration)

        let newGeneration = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: newGeneration)
        WirelessTransportPressure.beginSend(generation: newGeneration)
        WirelessTransportPressure.completeSend(generation: oldGeneration, sendStartedNs: 0)
        WirelessTransportPressure.observeSendBuffer(
            generation: oldGeneration,
            availableBytes: 1_000_000,
            frameBytes: 500_000,
            nowNs: 100
        )

        let snapshot = WirelessTransportPressure.snapshotForTest()
        XCTAssertEqual(newGeneration, snapshot.generation)
        XCTAssertEqual(1, snapshot.sendsInFlight)
        XCTAssertEqual(0, snapshot.bytesInFlight)
        XCTAssertNil(snapshot.availableSendBuffer)
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding(at: 101))
    }

    func testRetireClearsInFlightBytesAndInvalidatesGeneration() {
        let generation = WirelessTransportPressure.reset(wireless: true)
        WirelessTransportPressure.setReady(generation: generation)
        WirelessTransportPressure.beginSend(generation: generation, bytes: 128 * 1024)

        WirelessTransportPressure.retire(generation: generation)

        let snapshot = WirelessTransportPressure.snapshotForTest()
        XCTAssertNotEqual(generation, snapshot.generation)
        XCTAssertFalse(snapshot.wireless)
        XCTAssertEqual(0, snapshot.sendsInFlight)
        XCTAssertEqual(0, snapshot.bytesInFlight)
        XCTAssertFalse(WirelessTransportPressure.shouldPauseEncoding)
    }
}
