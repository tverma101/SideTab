import CoreMedia
import CoreVideo
import ScreenCaptureKit
import os
import XCTest
@testable import SideScreen

/// A continuation the test opens by hand, modelling a ScreenCaptureKit call
/// that only returns when the test decides it does.
private final class ManualGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var opened = false

    func wait() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        let pending = continuation
        continuation = nil
        opened = true
        lock.unlock()
        pending?.resume()
    }
}

private enum SampleBufferFactory {
    static func pixelBuffer(width: Int = 32, height: Int = 32) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess else { return nil }
        return buffer
    }

    /// A ready sample buffer wrapping an image, which is what a `.complete`
    /// screen frame looks like to the frame handler.
    static func readySampleBuffer() -> CMSampleBuffer? {
        guard let pixelBuffer = pixelBuffer() else { return nil }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format
        ) == noErr, let format else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }

    /// A null buffer — the only shape CoreMedia can report as invalid, and the
    /// shape the frame handler's `isValid` guard exists to survive.
    static func nullSampleBuffer() -> CMSampleBuffer {
        unsafeBitCast(nil as OpaquePointer?, to: CMSampleBuffer.self)
    }
}

final class ScreenCaptureTests: XCTestCase {

    // MARK: - Bounded timeout (SCShareableContent / startCapture / stopCapture)

    func testBoundedTimeoutReturnsCompletedWork() async throws {
        let value = try await ScreenCapture.withBoundedTimeout(
            seconds: 5,
            description: "test-immediate"
        ) {
            42
        }
        XCTAssertEqual(value, 42)
    }

    func testBoundedTimeoutPropagatesWorkFailure() async {
        struct Boom: Error {}
        do {
            _ = try await ScreenCapture.withBoundedTimeout(
                seconds: 5,
                description: "test-failure"
            ) {
                throw Boom()
            }
            XCTFail("expected the operation error to propagate")
        } catch is Boom {
            // pass
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// The regression this guards: a hung SCShareableContent must not keep the
    /// caller's await suspended, because nothing can cancel a hung XPC call.
    func testBoundedTimeoutUnblocksWhenWorkHangs() async throws {
        let gate = ManualGate()
        let started = Date()
        do {
            _ = try await ScreenCapture.withBoundedTimeout(
                seconds: 0.2,
                description: "test-hang"
            ) {
                try await gate.wait()
                return 1
            }
            XCTFail("expected the timeout to fire")
        } catch {
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, "ScreenCapture")
            XCTAssertEqual(nsError.code, 10)
            XCTAssertTrue(nsError.localizedDescription.contains("test-hang timed out"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0, "await must not wait on the hung work")

        // The work lands after the timeout already resumed the caller; it must
        // be dropped, not resumed again (a double resume traps with
        // SWIFT TASK CONTINUATION MISUSE).
        gate.open()
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    /// Blocked work used to take the timer down with it: once every
    /// global-queue thread was stuck, a hung capture restart never timed out
    /// and only relaunching the app recovered it.
    func testBoundedTimeoutFiresWhenGlobalQueueThreadsAreExhausted() async {
        let release = DispatchSemaphore(value: 0)
        let blockers = 80
        for _ in 0..<blockers {
            DispatchQueue.global(qos: .utility).async { release.wait() }
        }
        defer { for _ in 0..<blockers { release.signal() } }

        let probe = expectation(description: "global queues are exhausted")
        probe.isInverted = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { probe.fulfill() }
        await fulfillment(of: [probe], timeout: 1)

        let gate = ManualGate()
        let timedOut = expectation(description: "timeout fired")
        Task {
            _ = try? await ScreenCapture.withBoundedTimeout(seconds: 0.2, description: "test-starved") {
                try await gate.wait()
            }
            timedOut.fulfill()
        }
        await fulfillment(of: [timedOut], timeout: 5)
        gate.open()
    }

    func testNativeCadenceSamplesWithHeadroomAcrossUSBAndWireless() {
        XCTAssertEqual(ScreenCapture.minimumFrameInterval(targetFPS: 60, displayFPS: 60, connectionMode: .usb), CMTime(value: 1, timescale: 120))
        XCTAssertEqual(ScreenCapture.minimumFrameInterval(targetFPS: 60, displayFPS: 120, connectionMode: .usb), CMTime(value: 1, timescale: 60))
        XCTAssertEqual(ScreenCapture.minimumFrameInterval(targetFPS: 120, displayFPS: 120, connectionMode: .usb), CMTime(value: 1, timescale: 240))
        XCTAssertEqual(ScreenCapture.minimumFrameInterval(targetFPS: 60, displayFPS: 60, connectionMode: .wireless), CMTime(value: 1, timescale: 120))
        XCTAssertEqual(ScreenCapture.minimumFrameInterval(targetFPS: 60, displayFPS: 120, connectionMode: .wireless), CMTime(value: 1, timescale: 60))
    }

    // MARK: - Encode backpressure

    func testBackpressureAdmitsUpToTheLimit() {
        let backpressure = EncodeBackpressure()
        XCTAssertTrue(backpressure.admit())
        XCTAssertTrue(backpressure.admit())
        XCTAssertFalse(backpressure.admit(), "3 concurrent encodes must be refused")
        backpressure.release()
        XCTAssertTrue(backpressure.admit())
    }

    func testStaleDrainFromAnOlderSessionCannotDisableTheNewGate() {
        let oldSession = EncodeBackpressure()
        XCTAssertTrue(oldSession.admit())

        // The new session's queue starts while the old one's blocks are still
        // draining. Those drains decrement the old counter only — sharing one
        // counter is what used to let it go negative and admit every frame.
        let newSession = EncodeBackpressure()
        oldSession.release()
        oldSession.release()
        XCTAssertLessThan(oldSession.count, 0)
        XCTAssertEqual(newSession.count, 0)
        XCTAssertTrue(newSession.admit())
        XCTAssertTrue(newSession.admit())
        XCTAssertFalse(newSession.admit())
    }

    func testBackpressureFailsClosedOnANegativeCount() {
        let backpressure = EncodeBackpressure()
        XCTAssertTrue(backpressure.admit())
        // One release too many — how the old shared counter went negative and
        // silently switched backpressure off for the rest of the session.
        backpressure.release()
        backpressure.release()
        XCTAssertLessThan(backpressure.count, 0)
        XCTAssertFalse(backpressure.admit(), "a negative count must fail closed")

        // The next session gets its own gate, so the debt cannot outlive it.
        let nextSession = EncodeBackpressure()
        XCTAssertEqual(nextSession.count, 0)
        XCTAssertTrue(nextSession.admit())
    }

    // MARK: - StreamOutput gating

    func testStreamOutputDropsInvalidAndNonScreenBuffers() throws {
        let ready = try XCTUnwrap(SampleBufferFactory.readySampleBuffer())
        XCTAssertTrue(ready.isValid)
        XCTAssertTrue(StreamOutput.shouldDeliver(type: .screen, sampleBuffer: ready))
        XCTAssertFalse(StreamOutput.shouldDeliver(type: .audio, sampleBuffer: ready))

        let invalid = SampleBufferFactory.nullSampleBuffer()
        XCTAssertFalse(
            StreamOutput.shouldDeliver(type: .screen, sampleBuffer: invalid),
            "an invalid screen buffer has no pixels to decode"
        )
    }

    func testStreamOutputRepeatedDeliveryAndClearing() throws {
        let sample = try XCTUnwrap(SampleBufferFactory.readySampleBuffer())
        let output = StreamOutput()
        var delivered = 0
        output.onFrameReceived = { _ in delivered += 1 }
        for _ in 0..<24_000 {
            output.deliverFrame(sample, of: .screen)
        }
        XCTAssertEqual(delivered, 24_000)
        output.onFrameReceived = nil
        output.deliverFrame(sample, of: .screen)
        XCTAssertEqual(delivered, 24_000)
    }

    // MARK: - Session fences

    func testIdlePauseRequiresALiveStream() async throws {
        let capture = try await ScreenCapture()
        capture.pauseForIdle()
        XCTAssertFalse(capture.idlePaused, "pause must not latch with no live stream")
        capture.resumeFromIdle()
        XCTAssertFalse(capture.idlePaused)
    }

    func testDisplaySleepAndNoClientPauseAreIndependent() async throws {
        let capture = try await ScreenCapture()
        capture.markSessionLiveForTests()
        defer { capture.stopStreaming() }

        capture.pauseForDisplaySleep()
        capture.resumeFromIdle()
        XCTAssertTrue(capture.idlePaused, "A reconnect cannot resume capture while displays sleep")

        capture.pauseForIdle()
        XCTAssertTrue(capture.resumeFromDisplaySleep())
        XCTAssertTrue(capture.idlePaused, "Wake cannot override a no-client pause")

        capture.resumeFromIdle()
        XCTAssertFalse(capture.idlePaused)
        XCTAssertFalse(capture.resumeFromDisplaySleep(), "A duplicate wake cannot restart capture")
    }

    @MainActor
    func testSystemAndDisplaySleepHoldsPublishOnlyAggregateEdges() async throws {
        let capture = try await ScreenCapture()
        var transitions: [Bool] = []
        capture.onDisplaySleepChanged = { transitions.append($0) }
        defer { capture.stopStreaming() }

        capture.pauseForSystemSleep()
        capture.pauseForDisplaySleep()
        capture.markSessionLiveForTests()
        capture.pauseForIdle()
        capture.resumeFromSystemSleep()
        XCTAssertTrue(capture.displaySleeping)
        XCTAssertEqual(transitions, [true])

        capture.resumeFromDisplaySleep()
        XCTAssertFalse(capture.displaySleeping)
        XCTAssertTrue(capture.idlePaused, "The absent-client pause survives both wakes")
        capture.resumeFromDisplaySleep()
        XCTAssertEqual(transitions, [true, false])
    }

    @MainActor
    func testScreenLockPausesIndependentlyAndPublishesAggregateEdges() async throws {
        let capture = try await ScreenCapture()
        var transitions: [Bool] = []
        capture.onDisplaySleepChanged = { transitions.append($0) }
        capture.markSessionLiveForTests()
        defer { capture.stopStreaming() }

        capture.pauseForScreenLock()
        XCTAssertTrue(capture.displaySleeping)
        XCTAssertTrue(capture.idlePaused)
        XCTAssertEqual(transitions, [true])

        // Reconnect must not resume capture while screen is locked.
        capture.resumeFromIdle()
        XCTAssertTrue(capture.idlePaused)

        // Coexisting display sleep keeps standby active even if screen unlocks first.
        capture.pauseForDisplaySleep()
        capture.resumeFromScreenLock()
        XCTAssertTrue(capture.displaySleeping)
        XCTAssertEqual(transitions, [true])

        capture.resumeFromDisplaySleep()
        XCTAssertFalse(capture.displaySleeping)
        XCTAssertFalse(capture.idlePaused)
        XCTAssertEqual(transitions, [true, false])
    }

    func testDisplaySleepBeforeCaptureStartsStillHoldsThePause() async throws {
        let capture = try await ScreenCapture()
        capture.pauseForDisplaySleep()
        capture.markSessionLiveForTests()
        defer { capture.stopStreaming() }
        capture.requestRestartForTests(reason: "codec negotiated during sleep")
        XCTAssertTrue(capture.idlePaused)
        XCTAssertEqual(capture.restartDebugState.attempts, 0)
        XCTAssertFalse(capture.restartDebugState.inFlight)
    }

    func testIdlePauseFencesARebuildBeforeItPublishesACaptureSource() async throws {
        let capture = try await ScreenCapture()
        capture.markSessionLiveForTests()
        let entered = expectation(description: "rebuild entered")
        let gate = ManualGate()
        capture.restartTestGate = {
            entered.fulfill()
            try? await gate.wait()
        }
        defer {
            capture.stopStreaming()
            gate.open()
        }

        capture.requestRestartForTests(reason: "in flight")
        await fulfillment(of: [entered], timeout: 5)
        let rebuildingGeneration = capture.restartDebugState.generation
        capture.pauseForIdle()
        XCTAssertTrue(capture.idlePaused)
        XCTAssertGreaterThan(capture.restartDebugState.generation, rebuildingGeneration)
        capture.requestRestartForTests(reason: "stale wake")
        XCTAssertFalse(capture.restartDebugState.pending)
        gate.open()
        for _ in 0..<100 where capture.restartDebugState.inFlight {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(capture.restartDebugState.inFlight)
        XCTAssertEqual(capture.restartDebugState.attempts, 1)
    }

    func testStopIsIdempotentWithoutASession() async throws {
        let capture = try await ScreenCapture()
        capture.stopStreaming()
        capture.stopStreaming()
        capture.pauseForIdle()
        capture.resumeFromIdle()
        XCTAssertFalse(capture.idlePaused)
    }

    // MARK: - Restart latch (stale publication / serialization)

    /// A restart request that arrives while a rebuild is already running used to
    /// start a SECOND rebuild concurrently. Whichever finished last won, so a
    /// slower superseded attempt could publish its half-built SCStream over a
    /// newer generation's live one — leaking a started stream every time it
    /// raced. The latch must run at most one attempt at a time and still apply
    /// the newest request, not drop it.
    func testConcurrentRestartRequestsAreSerializedAndTheNewestStillRuns() async throws {
        let capture = try await ScreenCapture()
        capture.markSessionLiveForTests()

        let attemptStarted = expectation(description: "first rebuild entered")
        let releaseFirstAttempt = ManualGate()
        let coalesced = expectation(description: "coalesced attempt ran")
        let invocations = OSAllocatedUnfairLock(initialState: 0)
        capture.restartTestGate = {
            let invocation = invocations.withLock { value -> Int in
                value += 1
                return value
            }
            if invocation == 1 {
                attemptStarted.fulfill()
                try? await releaseFirstAttempt.wait()
            } else {
                coalesced.fulfill()
            }
        }
        defer { capture.restartTestGate = nil }

        capture.requestRestartForTests(reason: "first")
        await fulfillment(of: [attemptStarted], timeout: 5)
        capture.requestRestartForTests(reason: "second")
        capture.requestRestartForTests(reason: "third")
        XCTAssertEqual(capture.restartDebugState.attempts, 1)

        releaseFirstAttempt.open()
        await fulfillment(of: [coalesced], timeout: 5)
        for _ in 0..<100 where capture.restartDebugState.inFlight {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(capture.restartDebugState.attempts, 2)
        XCTAssertFalse(capture.restartDebugState.inFlight)
        XCTAssertFalse(capture.restartDebugState.pending)

        capture.stopStreaming()
    }

    /// stopStreaming() bumps the generation, so an in-flight rebuild must not
    /// resurrect capture afterwards. The worker also has to release its latch,
    /// or the next session's first restart would be folded into a dead worker.
    func testStopSupersedesAnInFlightRebuildAndReleasesTheLatch() async throws {
        let capture = try await ScreenCapture()
        capture.markSessionLiveForTests()

        let attemptStarted = expectation(description: "rebuild entered")
        let releaseAttempt = ManualGate()
        let attemptLeft = expectation(description: "rebuild left")
        capture.restartTestGate = {
            attemptStarted.fulfill()
            try? await releaseAttempt.wait()
            attemptLeft.fulfill()
        }
        defer { capture.restartTestGate = nil }

        capture.requestRestartForTests(reason: "in flight")
        await fulfillment(of: [attemptStarted], timeout: 5)
        capture.stopStreaming()
        releaseAttempt.open()
        await fulfillment(of: [attemptLeft], timeout: 5)

        // The abandoned attempt must not restart the worker, and nothing may be
        // left in flight for the next session.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(capture.restartDebugState.inFlight)
        XCTAssertFalse(capture.restartDebugState.pending)
    }
}
