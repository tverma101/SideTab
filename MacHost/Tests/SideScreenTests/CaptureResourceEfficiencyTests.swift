import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import XCTest
@testable import SideScreen

/// PR 4 resource-efficiency contracts: session-derived queue depth, pinned
/// IOSurface release on every pause reason, static-screen sampling policy,
/// dirty-rect early exit, memoized FPS ladder, HDR O(1) leases and pool
/// release, dither scratch reuse parity, FrameSkipper stride sampling, and
/// the virtual-display refresh ceiling.
final class CaptureResourceEfficiencyTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    // MARK: - Session-derived queueDepth

    func testQueueDepthDerivesFromTransportAndFPS() {
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 30), 3)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 60), 3,
                       "USB <= 60 FPS uses 3 (2 in-flight + 1 cached replay) without starving SCK")
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 61), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 120), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 240), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .wireless, fps: 30), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .wireless, fps: 60), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .wireless, fps: 120), 4,
                       "wireless keeps slack for large VT frames")
    }

    // MARK: - lastPixelBuffer retention on .noClient vs release on host sleep

    func testNoClientPauseRetainsReplayBufferWhileHostSleepReleasesIt() async throws {
        let capture = try await ScreenCapture()
        capture.markSessionLiveForTests()
        defer { capture.stopStreaming() }

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        capture.seedLastPixelBufferForTests(buffer)
        XCTAssertTrue(capture.hasCachedPixelBufferForTests)

        capture.pauseForIdle()
        XCTAssertTrue(capture.hasCachedPixelBufferForTests,
                      ".noClient pause must keep the replay IOSurface for instant reconnect IDR")
        capture.resumeFromIdle()

        capture.pauseForScreenLock()
        XCTAssertFalse(capture.hasCachedPixelBufferForTests,
                       "host sleep/lock must release the cached IOSurface")
    }

    // MARK: - Static-screen sampling policy

    func testPolicyStepsDownAfterTwoAndHalfSecondsClean() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        XCTAssertEqual(policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0), .none)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 1_000 * ms), .none)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 2_400 * ms), .none,
                       "must not step down before 2.5 s")
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 2_500 * ms), .stepDown)
        XCTAssertTrue(policy.isSteppedDown)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms), .none,
                       "already stepped down — no repeated step-downs")
    }

    func testPolicyRestoresOnFirstChangedFrame() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        _ = policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0)
        _ = policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms)
        XCTAssertTrue(policy.isSteppedDown)
        XCTAssertEqual(policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 3_100 * ms), .restore)
        XCTAssertFalse(policy.isSteppedDown)
    }

    func testPolicyRestoresOnOwedKeyframeEvenWhenClean() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        _ = policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0)
        _ = policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: true, nowNs: 3_050 * ms), .restore)
    }

    func testPolicyChangedFrameResetsIdleTimer() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        _ = policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0)
        _ = policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 2_000 * ms)
        // Motion at 2 s restarts the idle clock; 2.4 s later is not enough.
        _ = policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 2_000 * ms)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 4_400 * ms), .none)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 4_500 * ms), .stepDown)
    }

    func testPolicyForceRestoreOnlyFiresWhenSteppedDownAndResetsIdleClock() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        XCTAssertFalse(policy.forceRestore(nowNs: 0))
        _ = policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0)
        _ = policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms)
        XCTAssertTrue(policy.forceRestore(nowNs: 3_100 * ms))
        XCTAssertFalse(policy.isSteppedDown)
        XCTAssertFalse(policy.forceRestore(nowNs: 3_200 * ms))
        // Clean frame immediately after forceRestore must NOT re-step-down.
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_300 * ms), .none)
        XCTAssertEqual(policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 5_700 * ms), .stepDown)
    }

    func testCoordinatorIgnoresStaleGenerationAndBacksOffOnFailure() {
        var coord = ScreenCapture.StaticScreenSamplingCoordinator()
        let base60 = CMTime(value: 1, timescale: 120)
        coord.reset(generation: 1)
        XCTAssertFalse(coord.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0))
        XCTAssertTrue(coord.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms))
        XCTAssertEqual(coord.beginSync(generation: 1, baseMinimumFrameInterval: base60, nowNs: 3_000 * ms), true)
        XCTAssertTrue(coord.inFlight)
        // Wrong generation cannot claim or finish.
        XCTAssertNil(coord.beginSync(generation: 2, baseMinimumFrameInterval: base60, nowNs: 3_010 * ms))

        // Reset to generation 2 while gen 1 update is in flight, then step down gen 2.
        coord.reset(generation: 2)
        _ = coord.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 4_000 * ms)
        _ = coord.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 7_000 * ms)
        XCTAssertEqual(coord.beginSync(generation: 2, baseMinimumFrameInterval: base60, nowNs: 7_000 * ms), true)
        XCTAssertFalse(coord.finishSync(generation: 2, appliedSteppedDown: true, succeeded: true, nowNs: 7_010 * ms))
        XCTAssertTrue(coord.appliedSteppedDown)

        // Late gen-1 restore completion must NOT clobber gen-2 appliedSteppedDown.
        XCTAssertFalse(coord.finishSync(generation: 1, appliedSteppedDown: false, succeeded: true, nowNs: 7_020 * ms))
        XCTAssertTrue(coord.appliedSteppedDown)

        // Motion while gen-2 restore fails backs off instead of tight-looping.
        XCTAssertTrue(coord.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 7_100 * ms))
        XCTAssertEqual(coord.beginSync(generation: 2, baseMinimumFrameInterval: base60, nowNs: 7_100 * ms), false)
        XCTAssertFalse(coord.finishSync(generation: 2, appliedSteppedDown: false, succeeded: false, nowNs: 7_110 * ms))
        XCTAssertFalse(coord.needsSync(nowNs: 7_200 * ms), "failure backoff must suppress tight retries")
        XCTAssertTrue(coord.needsSync(nowNs: 9_110 * ms), "retry permitted after 2 s backoff")

        // Force restore clears backoff immediately.
        XCTAssertEqual(coord.beginSync(generation: 2, baseMinimumFrameInterval: base60, nowNs: 9_110 * ms), false)
        XCTAssertFalse(coord.finishSync(generation: 2, appliedSteppedDown: false, succeeded: false, nowNs: 9_120 * ms))
        XCTAssertTrue(coord.forceRestore(nowNs: 9_130 * ms))
        XCTAssertEqual(coord.beginSync(generation: 2, baseMinimumFrameInterval: base60, nowNs: 9_130 * ms), false)
        // Motion->idle flip while in-flight triggers an immediate follow-up on success.
        XCTAssertFalse(coord.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 12_000 * ms))
        XCTAssertTrue(coord.finishSync(generation: 2, appliedSteppedDown: false, succeeded: true, nowNs: 12_010 * ms))
    }

    func testCoordinatorDoesNotStepUpWhenBaseRateIsBelowIdleFPS() {
        var coord = ScreenCapture.StaticScreenSamplingCoordinator()
        coord.reset(generation: 1)
        let base10 = CMTime(value: 1, timescale: 10)
        _ = coord.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0)
        _ = coord.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms)
        XCTAssertNil(coord.beginSync(generation: 1, baseMinimumFrameInterval: base10, nowNs: 3_000 * ms),
                     "10 FPS stream must not step up to 15 FPS")
    }

    func testPolicyUnknownDirtyMetadataCountsAsMotion() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        _ = policy.observe(frameHasChanges: nil, keyframeOwed: false, nowNs: 0)
        _ = policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms)
        XCTAssertTrue(policy.isSteppedDown)
        XCTAssertEqual(policy.observe(frameHasChanges: nil, keyframeOwed: false, nowNs: 3_100 * ms), .restore,
                       "nil metadata must not read as a clean static screen")
    }

    func testSamplingConfigurationBuilderPreservesGeometryAndSwapsInterval() {
        let base = ScreenCapture.SamplingConfiguration(
            width: 2800, height: 1752,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            minimumFrameInterval: CMTime(value: 1, timescale: 240),
            queueDepth: 2,
            colorSpaceName: nil,
            showsCursor: true
        )
        let idle = ScreenCapture.samplingConfiguration(
            from: base,
            minimumFrameInterval: ScreenCapture.StaticScreenSamplingPolicy.idleMinimumFrameInterval
        )
        XCTAssertEqual(idle.width, 2800)
        XCTAssertEqual(idle.height, 1752)
        XCTAssertEqual(idle.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(idle.queueDepth, 2)
        XCTAssertTrue(idle.showsCursor)
        XCTAssertEqual(idle.minimumFrameInterval, CMTime(value: 1, timescale: 15))
        XCTAssertEqual(ScreenCapture.StaticScreenSamplingPolicy.idleSamplingFPS, 15,
                       "worst motion-detection latency is one 15 FPS interval (~67 ms)")
    }

    // MARK: - Dirty-rect early exit

    func testDirtyRectEarlyExitReturnsTrueAtFirstChangedRect() throws {
        // A changed rect first, garbage after: the gate must answer true
        // without decoding the remainder (the old scan returned nil here).
        let mixed: [Any] = [
            NSDictionary(dictionary: CGRectCreateDictionaryRepresentation(CGRect(x: 0, y: 0, width: 10, height: 10))),
            "not-a-rect",
        ]
        let sample = try makeDirtyRectSample(mixed as NSArray as CFArray)
        XCTAssertEqual(CaptureDirtyRectGate.frameHasChanges(CaptureDirtyRectGate.attachments(for: sample)), true)
    }

    func testDirtyRectEmptyThenChangedIsStillAChange() throws {
        let sample = try makeDirtyRectSample(dictionaryArray([
            CGRect(x: 0, y: 0, width: 0, height: 0),
            CGRect(x: 5, y: 5, width: 10, height: 10),
        ]))
        XCTAssertEqual(CaptureDirtyRectGate.frameHasChanges(CaptureDirtyRectGate.attachments(for: sample)), true)
    }

    func testDirtyRectGarbageBeforeAnyChangeIsStillUnknown() throws {
        // Early exit must not skip the type-check: junk before the first
        // decodable rect is still "unknown", never "clean".
        let mixed: [Any] = [
            "not-a-rect",
            NSDictionary(dictionary: CGRectCreateDictionaryRepresentation(CGRect(x: 0, y: 0, width: 10, height: 10))),
        ]
        let sample = try makeDirtyRectSample(mixed as NSArray as CFArray)
        XCTAssertNil(CaptureDirtyRectGate.frameHasChanges(CaptureDirtyRectGate.attachments(for: sample)))
    }

    // MARK: - Memoized FPS ladder

    func testFPSLadderIsMemoizedPerMaxFPS() {
        let controller = USBAdaptiveLoadController()
        controller.reset(generation: 1, maxFPS: 120)
        XCTAssertEqual(controller.snapshotForTest().fpsLevels, [60, 90, 120])

        // Downshift/ramp checks read the memoized ladder; it must not drift.
        controller.observeSendsInFlight(generation: 1, count: 3, nowNs: 100 * ms)
        XCTAssertEqual(controller.motionTargetFPS(maxFPS: 120, nowNs: 100 * ms), 90)
        XCTAssertEqual(controller.snapshotForTest().fpsLevels, [60, 90, 120])

        // A ceiling change rebuilds the ladder exactly once.
        _ = controller.motionTargetFPS(maxFPS: 90, nowNs: 200 * ms)
        XCTAssertEqual(controller.snapshotForTest().fpsLevels, [60, 90])
        _ = controller.motionTargetFPS(maxFPS: 60, nowNs: 300 * ms)
        XCTAssertEqual(controller.snapshotForTest().fpsLevels, [60])
    }

    // MARK: - HDRConverter: O(1) lease lookup, cached setup, pool release

    func testHDRConvertWithLeaseReturnsIDAndPoolReleaseDropsLeases() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.bool(forKey: "SideScreen_exp_hdr")
        defer {
            defaults.set(previous, forKey: "SideScreen_exp_hdr")
            HDRConverter.releasePool()
        }
        defaults.set(true, forKey: "SideScreen_exp_hdr")
        HDRConverter.releasePool()
        HDRConverter.ensureSetup(width: 32, height: 16)
        let source = try make420VideoBuffer(width: 32, height: 16, yValue: 128, cb: 128, cr: 128)
        // The pool is process-global and other suites may have leased from
        // it, so assert deltas from the post-setup baseline, not absolutes.
        let baseline = HDRConverter.poolSnapshotForTest()

        let converted = try XCTUnwrap(HDRConverter.convertWithLease(source))
        XCTAssertEqual(HDRConverter.leaseID(for: converted.buffer), converted.leaseID,
                       "lease lookup by buffer identity must agree with the returned ID")
        var snapshot = HDRConverter.poolSnapshotForTest()
        XCTAssertEqual(snapshot.leaseCount, baseline.leaseCount + 1)
        XCTAssertEqual(snapshot.freeCount, baseline.freeCount - 1)

        HDRConverter.release(leaseID: converted.leaseID)
        snapshot = HDRConverter.poolSnapshotForTest()
        XCTAssertEqual(snapshot.leaseCount, baseline.leaseCount)
        XCTAssertEqual(snapshot.freeCount, baseline.freeCount)
        XCTAssertNil(HDRConverter.leaseID(for: converted.buffer))

        // Pool release drops every free buffer and moves live leases to retired
        // without invalidating isTenBitPQActive/setupEnabled consistency.
        let leasedBeforeRelease = try XCTUnwrap(HDRConverter.convertWithLease(source))
        XCTAssertTrue(HDRConverter.isTenBitPQActive(width: 32, height: 16))
        HDRConverter.releasePool()
        XCTAssertFalse(HDRConverter.isTenBitPQActive(width: 32, height: 16))
        XCTAssertNil(HDRConverter.leaseID(for: leasedBeforeRelease.buffer))
        snapshot = HDRConverter.poolSnapshotForTest()
        XCTAssertEqual(snapshot.freeCount, 0)
        XCTAssertEqual(snapshot.leaseCount, 0)
        XCTAssertEqual(snapshot.geometry, .unbuilt)
    }

    func testHDRConvertDoesNotRereadDefaultsPerFrame() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.bool(forKey: "SideScreen_exp_hdr")
        defer {
            defaults.set(previous, forKey: "SideScreen_exp_hdr")
            HDRConverter.releasePool()
        }
        defaults.set(true, forKey: "SideScreen_exp_hdr")
        HDRConverter.ensureSetup(width: 32, height: 16)
        let source = try make420VideoBuffer(width: 32, height: 16, yValue: 128, cb: 128, cr: 128)

        // Flipping the preference after setup must not change this session:
        // convert consults the flag ensureSetup cached, never UserDefaults.
        defaults.set(false, forKey: "SideScreen_exp_hdr")
        let converted = HDRConverter.convertWithLease(source)
        XCTAssertNotNil(converted, "convert must use the session-cached enabled flag")
        if let converted {
            HDRConverter.release(leaseID: converted.leaseID)
        }
    }

    // MARK: - DitherPass: buffer reuse and unmutated-source parity

    func testDitherScratchIsReusedAndReleased() throws {
        DitherPass.releaseBuffers()
        XCTAssertEqual(DitherPass.scratchCapacityForTest, 0)
        let knobs = DitherPass.Knobs(ampMax: 2, kQ16: 88, budgetUs: 1_000_000)
        let first = try makeDitherBuffer(width: 64, height: 32)
        XCTAssertTrue(DitherPass.apply(first, knobs: knobs))
        let capacity = DitherPass.scratchCapacityForTest
        XCTAssertGreaterThan(capacity, 0)
        XCTAssertEqual(capacity, 9 * 64, "ring (8 rows) + row snapshot, reused across frames")

        // A second, narrower frame reuses the same scratch (no regrowth).
        let second = try makeDitherBuffer(width: 32, height: 32)
        XCTAssertTrue(DitherPass.apply(second, knobs: knobs))
        XCTAssertEqual(DitherPass.scratchCapacityForTest, capacity)

        DitherPass.releaseBuffers()
        XCTAssertEqual(DitherPass.scratchCapacityForTest, 0)
        // And it regrows for the next frame after release.
        let third = try makeDitherBuffer(width: 32, height: 32)
        XCTAssertTrue(DitherPass.apply(third, knobs: knobs))
        XCTAssertGreaterThan(DitherPass.scratchCapacityForTest, 0)
        DitherPass.releaseBuffers()
    }

    func testDitherFusedPassMatchesAcrossIdenticalFrames() throws {
        // The fused measure+apply pass must be deterministic and must never
        // measure against already-written pixels: gradient rows read the
        // same pristine source on every frame, so two identical captures
        // dither to identical bytes.
        let knobs = DitherPass.Knobs(ampMax: 2, kQ16: 88, budgetUs: 1_000_000)
        let a = try makeDitherBuffer(width: 128, height: 64)
        let b = try makeDitherBuffer(width: 128, height: 64)
        XCTAssertTrue(DitherPass.apply(a, knobs: knobs))
        XCTAssertTrue(DitherPass.apply(b, knobs: knobs))
        XCTAssertEqual(try yPlaneBytes(a), try yPlaneBytes(b))
        DitherPass.releaseBuffers()
    }

    // MARK: - FrameSkipper: stride sampling and thread-safe counters

    func testFrameSkipperStrideSamplingIgnoresUnsampledPixel() throws {
        let base = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        let offGrid = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        try setYByte(offGrid, row: 1, col: 1, value: 200)  // row 1 / col 1 are never sampled
        XCTAssertEqual(FrameSkipper.hash(base), FrameSkipper.hash(offGrid),
                       "changes between sample points are invisible by design")
    }

    func testFrameSkipperStrideSamplingSeesSampledPixel() throws {
        let base = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        let onGrid = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        try setYByte(onGrid, row: 0, col: 0, value: 200)
        XCTAssertNotEqual(FrameSkipper.hash(base), FrameSkipper.hash(onGrid))
        let chroma = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        try setCbCrByte(chroma, row: 8, col: 16, value: 90)
        XCTAssertNotEqual(FrameSkipper.hash(base), FrameSkipper.hash(chroma))
    }

    func testFrameSkipperCountersAreThreadSafeWithSkipPathAndSmallDims() throws {
        FrameSkipper.resetForTest()
        let buffer = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        let first = FrameSkipper.decide(buffer, keepaliveNs: 1_500_000_000)
        XCTAssertFalse(first.skip)
        FrameSkipper.noteSent(hash: first.hash)

        let total = 1000
        DispatchQueue.concurrentPerform(iterations: total) { i in
            let decision = FrameSkipper.decide(buffer, keepaliveNs: 1_500_000_000)
            if !decision.skip || i % 97 == 0 {
                FrameSkipper.noteSent(hash: decision.hash)
            }
        }
        let stats = FrameSkipper.statsForTest()
        XCTAssertEqual(stats.calls, total + 1, "every concurrent decide must be counted exactly once")
        XCTAssertGreaterThan(stats.skips, 0, "skip path must actually be exercised concurrently")
        XCTAssertLessThanOrEqual(stats.skips, total)

        // Small/non-multiple-of-8 dimensions stay in bounds.
        let tiny = try make420VideoBuffer(width: 6, height: 6, yValue: 42, cb: 120, cr: 130)
        _ = FrameSkipper.hash(tiny)
    }

    // MARK: - PatternInjector: pre-render reuse and cache release

    func testPatternPreRenderProducesIdenticalYAndCbCrAndInvalidatesOnResize() throws {
        PatternInjector.releaseCachedPattern()
        PatternInjector.resetSessionLogging()
        defer {
            PatternInjector.releaseCachedPattern()
            PatternInjector.resetSessionLogging()
        }
        let a = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        let b = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(a, kind: "color")
        PatternInjector.fill(b, kind: "color")  // served from the pre-render
        XCTAssertEqual(try yPlaneBytes(a), try yPlaneBytes(b))
        XCTAssertEqual(try cbCrPlaneBytes(a), try cbCrPlaneBytes(b))

        // Resized buffer must invalidate the pre-render cache and fill both planes.
        let bigger = try make420VideoBuffer(width: 96, height: 48, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(bigger, kind: "gradient")
        let rows = try yPlaneBytes(bigger)
        XCTAssertLessThan(rows[0], rows[rows.count - 96])
    }

    func testPatternFillAfterCacheReleaseStillRenders() throws {
        let buffer = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(buffer, kind: "stepped")
        PatternInjector.releaseCachedPattern()
        PatternInjector.fill(buffer, kind: "stepped")
        // Stepped bands vary down the rows at a fixed column.
        let rows = try yPlaneBytes(buffer)
        let column = stride(from: 0, to: rows.count, by: 64).map { rows[$0] }
        XCTAssertGreaterThan(Set(column).count, 1, "stepped pattern must still render after release")
    }

    func testPatternUnsupportedFormatLeavesPixelsUntouched() throws {
        PatternInjector.resetSessionLogging()
        defer { PatternInjector.resetSessionLogging() }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let bgra = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(bgra, [])
        let base = CVPixelBufferGetBaseAddressOfPlane(bgra, 0)!.assumingMemoryBound(to: UInt8.self)
        base[0] = 77
        CVPixelBufferUnlockBaseAddress(bgra, [])
        PatternInjector.fill(bgra, kind: "gradient")
        CVPixelBufferLockBaseAddress(bgra, [.readOnly])
        defer { CVPixelBufferUnlockBaseAddress(bgra, [.readOnly]) }
        let after = CVPixelBufferGetBaseAddressOfPlane(bgra, 0)!.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(after[0], 77)
    }

    func testPatternSignatureInvalidatesOnKindChange() throws {
        PatternInjector.releaseCachedPattern()
        PatternInjector.resetSessionLogging()
        defer {
            PatternInjector.releaseCachedPattern()
            PatternInjector.resetSessionLogging()
        }
        let color = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(color, kind: "color")
        let gradient = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(gradient, kind: "gradient")
        XCTAssertNotEqual(try yPlaneBytes(color), try yPlaneBytes(gradient),
                          "a kind change must not reuse the previous pre-render")
    }

    func testPatternSignatureInvalidatesOnRangeChange() throws {
        PatternInjector.releaseCachedPattern()
        PatternInjector.resetSessionLogging()
        defer {
            PatternInjector.releaseCachedPattern()
            PatternInjector.resetSessionLogging()
        }
        let video = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(video, kind: "gradient")
        var full: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, 64, 32,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &full
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let fullBuffer = try XCTUnwrap(full)
        PatternInjector.fill(fullBuffer, kind: "gradient")
        XCTAssertNotEqual(try yPlaneBytes(video), try yPlaneBytes(fullBuffer),
                          "video-range and full-range pre-renders must not share a cache entry")
    }

    func testEncoderReleasesExplicitHDRLeaseWhenSessionIsSuspended() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.bool(forKey: "SideScreen_exp_hdr")
        defer {
            defaults.set(previous, forKey: "SideScreen_exp_hdr")
            HDRConverter.releasePool()
        }
        defaults.set(true, forKey: "SideScreen_exp_hdr")
        HDRConverter.releasePool()
        HDRConverter.ensureSetup(width: 32, height: 16)
        let source = try make420VideoBuffer(width: 32, height: 16, yValue: 128, cb: 128, cr: 128)
        let converted = try XCTUnwrap(HDRConverter.convertWithLease(source))
        let baseline = HDRConverter.poolSnapshotForTest()
        let encoder = VideoEncoder(
            width: 32,
            height: 16,
            codec: .hevc,
            bitrateMbps: 20,
            quality: "ultralow",
            frameRate: 30
        )
        encoder.suspend()
        encoder.encode(
            pixelBuffer: converted.buffer,
            presentationTimeStamp: CMTime(value: 1, timescale: 60),
            hdrLeaseID: converted.leaseID
        )
        let after = HDRConverter.poolSnapshotForTest()
        XCTAssertEqual(after.leaseCount, baseline.leaseCount - 1,
                       "a suspended session must release the caller-supplied lease")
        XCTAssertEqual(after.freeCount, baseline.freeCount + 1)
    }

    // MARK: - VirtualDisplayManager refresh ceiling

    func testVirtualDisplayRefreshCeilingIs240() throws {
        XCTAssertEqual(VirtualDisplayLimits.maxRefreshRate, 240)
        XCTAssertEqual(try VirtualDisplayLimits.resolve(width: 1920, height: 1080, refreshRate: 960, hiDPI: false).refreshRate, 240)
        XCTAssertEqual(try VirtualDisplayLimits.resolve(width: 1920, height: 1080, refreshRate: 244, hiDPI: false).refreshRate, 240)
        XCTAssertEqual(try VirtualDisplayLimits.resolve(width: 1920, height: 1080, refreshRate: 120, hiDPI: false).refreshRate, 120)
    }

    // MARK: - Helpers

    private func dictionaryArray(_ rects: [CGRect]) -> CFArray {
        rects.map { NSDictionary(dictionary: CGRectCreateDictionaryRepresentation($0)) } as NSArray as CFArray
    }

    private func makeDirtyRectSample(_ dirtyRects: CFArray) throws -> CMSampleBuffer {
        let description = try CMVideoFormatDescription(
            videoCodecType: CMFormatDescription.MediaSubType(rawValue: kCMVideoCodecType_422YpCbCr8),
            width: 64,
            height: 64
        )
        var sampleTiming = CMSampleTimingInfo.invalid
        sampleTiming.duration = CMTime(value: 1, timescale: 60)
        sampleTiming.presentationTimeStamp = CMTime(value: 0, timescale: 60)
        var buffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: description,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &sampleTiming,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &buffer
        )
        XCTAssertEqual(createStatus, noErr)
        let sample = try XCTUnwrap(buffer)
        let attachments = try XCTUnwrap(
            CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
        )
        let first = try XCTUnwrap(CFArrayGetValueAtIndex(attachments, 0))
        let attachment = Unmanaged<NSMutableDictionary>.fromOpaque(first).takeUnretainedValue()
        attachment.setObject(dirtyRects, forKey: SCStreamFrameInfo.dirtyRects.rawValue as NSString)
        return sample
    }

    private func make420VideoBuffer(width: Int, height: Int, yValue: UInt8, cb: UInt8, cr: UInt8) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            for x in 0..<width { y[row * yRow + x] = yValue }
        }
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<height / 2 {
            for x in 0..<width / 2 {
                c[row * cRow + x * 2] = cb
                c[row * cRow + x * 2 + 1] = cr
            }
        }
        return buffer
    }

    private func makeDitherBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        let buffer = try make420VideoBuffer(width: width, height: height, yValue: 0, cb: 128, cr: 128)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            for x in 0..<width {
                y[row * yRow + x] = UInt8(min(255, x * 2 + row))
            }
        }
        return buffer
    }

    private func yPlaneBytes(_ buffer: CVPixelBuffer) throws -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, [.readOnly])
        defer { CVPixelBufferUnlockBaseAddress(buffer, [.readOnly]) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(w * h)
        for row in 0..<h {
            for x in 0..<w { bytes.append(y[row * rowBytes + x]) }
        }
        return bytes
    }

    private func cbCrPlaneBytes(_ buffer: CVPixelBuffer) throws -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, [.readOnly])
        defer { CVPixelBufferUnlockBaseAddress(buffer, [.readOnly]) }
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer) / 2
        var bytes: [UInt8] = []
        bytes.reserveCapacity(w * h)
        for row in 0..<h {
            for x in 0..<w { bytes.append(c[row * rowBytes + x]) }
        }
        return bytes
    }

    private func setYByte(_ buffer: CVPixelBuffer, row: Int, col: Int, value: UInt8) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        y[row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + col] = value
    }

    private func setCbCrByte(_ buffer: CVPixelBuffer, row: Int, col: Int, value: UInt8) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        c[row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + col] = value
    }
}
