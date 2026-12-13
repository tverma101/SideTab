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
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 30), 2)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 60), 2,
                       "USB <= 60 FPS frees ~15 MB of pinned IOSurface memory")
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 61), 3)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 120), 3)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .usb, fps: 240), 3)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .wireless, fps: 30), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .wireless, fps: 60), 4)
        XCTAssertEqual(ScreenCapture.queueDepth(connectionMode: .wireless, fps: 120), 4,
                       "wireless keeps slack for large VT frames")
    }

    // MARK: - lastPixelBuffer release on .noClient pause

    func testNoClientPauseReleasesCachedPixelBuffer() async throws {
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
        XCTAssertFalse(capture.hasCachedPixelBufferForTests,
                       ".noClient pause must release the pinned replay IOSurface")
        capture.resumeFromIdle()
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

    func testPolicyForceRestoreOnlyFiresWhenSteppedDown() {
        var policy = ScreenCapture.StaticScreenSamplingPolicy()
        XCTAssertFalse(policy.forceRestore())
        _ = policy.observe(frameHasChanges: true, keyframeOwed: false, nowNs: 0)
        _ = policy.observe(frameHasChanges: false, keyframeOwed: false, nowNs: 3_000 * ms)
        XCTAssertTrue(policy.forceRestore())
        XCTAssertFalse(policy.isSteppedDown)
        XCTAssertFalse(policy.forceRestore())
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

        // Pool release drops every free buffer and forgets live leases.
        HDRConverter.releasePool()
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

    func testFrameSkipperCountersAreThreadSafe() throws {
        FrameSkipper.resetForTest()
        let buffer = try make420VideoBuffer(width: 64, height: 32, yValue: 100, cb: 128, cr: 128)
        let total = 1000
        DispatchQueue.concurrentPerform(iterations: total) { _ in
            _ = FrameSkipper.decide(buffer, keepaliveNs: 1_500_000_000)
        }
        let stats = FrameSkipper.statsForTest()
        XCTAssertEqual(stats.calls, total, "every concurrent decide must be counted exactly once")
        XCTAssertLessThanOrEqual(stats.skips, total)
    }

    // MARK: - PatternInjector: pre-render reuse and cache release

    func testPatternPreRenderProducesIdenticalFrames() throws {
        PatternInjector.releaseCachedPattern()
        PatternInjector.resetSessionLogging()
        defer {
            PatternInjector.releaseCachedPattern()
            PatternInjector.resetSessionLogging()
        }
        let a = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        let b = try make420VideoBuffer(width: 64, height: 32, yValue: 0, cb: 0, cr: 0)
        PatternInjector.fill(a, kind: "gradient")
        PatternInjector.fill(b, kind: "gradient")  // served from the pre-render
        XCTAssertEqual(try yPlaneBytes(a), try yPlaneBytes(b))
        // Gradient sanity: it ramps top to bottom (row 0 dark, last row bright).
        let rows = try yPlaneBytes(a)
        XCTAssertLessThan(rows[0], rows[rows.count - 64])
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
