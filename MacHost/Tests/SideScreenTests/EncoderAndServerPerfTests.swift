import XCTest
import CoreMedia
import CoreVideo
import VideoToolbox
import os
@testable import SideScreen

/// Coverage for the encoder/server resource pass: in-place rate updates,
/// suspend/resume, single-copy Annex-B conversion, CF-level attachment
/// parsing, transport-aware send budgets, the video-input offset cursor,
/// the pipeline-log throttle, explicit send-start timestamps, and the
/// in-place handshake parser's new prefix helper.
final class EncoderAndServerPerfTests: XCTestCase {

    // MARK: - Transport-aware FrameSendBudget

    private func reserveAccepted(_ budget: FrameSendBudget, bytes: Int) -> Bool {
        if case .accepted = budget.reserve(bytes: bytes, transportGeneration: 1) {
            return true
        }
        return false
    }

    func testWirelessBudgetAdmitsSixFramesThenSaturates() {
        let budget = FrameSendBudget()
        budget.reset(generation: 1, transportGeneration: 1, wireless: true)
        for _ in 0..<6 {
            XCTAssertTrue(reserveAccepted(budget, bytes: 1024))
        }
        XCTAssertFalse(
            reserveAccepted(budget, bytes: 1024),
            "a seventh wireless frame must saturate at the 6-frame budget"
        )
    }

    func testWirelessBudgetEnforcesEightMiBByteCap() {
        let budget = FrameSendBudget()
        budget.reset(generation: 1, transportGeneration: 1, wireless: true)
        XCTAssertTrue(reserveAccepted(budget, bytes: 5 * 1024 * 1024))
        XCTAssertFalse(
            reserveAccepted(budget, bytes: 5 * 1024 * 1024),
            "5 MiB + 5 MiB exceeds the 8 MiB wireless byte budget"
        )
    }

    func testUSBBudgetAdmitsSixteenFramesThenSaturates() {
        let budget = FrameSendBudget()
        budget.reset(generation: 1, transportGeneration: 1, wireless: false)
        for _ in 0..<16 {
            XCTAssertTrue(reserveAccepted(budget, bytes: 1024))
        }
        XCTAssertFalse(reserveAccepted(budget, bytes: 1024))
    }

    func testUSBBudgetEnforcesSixteenMiBCap() {
        let budget = FrameSendBudget()
        budget.reset(generation: 1, transportGeneration: 1, wireless: false)
        XCTAssertTrue(reserveAccepted(budget, bytes: 9 * 1024 * 1024))
        XCTAssertFalse(reserveAccepted(budget, bytes: 8 * 1024 * 1024))
    }

    func testTransportLimitsAreDistinctAndAboveEncodeBackpressure() {
        XCTAssertEqual(FrameSendBudget.limits(wireless: true).frames, 6)
        XCTAssertEqual(FrameSendBudget.limits(wireless: true).bytes, 8 * 1024 * 1024)
        XCTAssertEqual(FrameSendBudget.limits(wireless: false).frames, 16)
        XCTAssertEqual(FrameSendBudget.limits(wireless: false).bytes, 16 * 1024 * 1024)
        // Still comfortably above the 2-frame encode backpressure so normal
        // bursts never cancel a healthy stream.
        XCTAssertGreaterThan(
            FrameSendBudget.limits(wireless: true).frames,
            WirelessFreshnessPolicy.maxSenderInFlightFrames
        )
        XCTAssertGreaterThan(
            FrameSendBudget.limits(wireless: false).frames,
            WirelessFreshnessPolicy.maxSenderInFlightFrames
        )
    }

    func testCompletedWirelessReservationFreesBudgetSlot() {
        let budget = FrameSendBudget()
        budget.reset(generation: 1, transportGeneration: 1, wireless: true)
        for _ in 0..<6 {
            XCTAssertTrue(reserveAccepted(budget, bytes: 1024))
        }
        // A completion before saturation frees the slot (saturation itself
        // latches the budget inactive until the next reset, by design).
        budget.complete(generation: 1, bytes: 1024)
        XCTAssertTrue(reserveAccepted(budget, bytes: 1024))
        XCTAssertFalse(reserveAccepted(budget, bytes: 1024))
    }

    // MARK: - Pipeline log throttle

    func testHealthyPipelineLogIsThrottledToFifteenSeconds() {
        XCTAssertFalse(StreamingServer.shouldLogPipeline(
            droppedFrames: 0, backlog: 0, verbose: false, secondsSinceLastLog: 1
        ))
        XCTAssertFalse(StreamingServer.shouldLogPipeline(
            droppedFrames: 0, backlog: 2, verbose: false, secondsSinceLastLog: 14.9
        ))
        XCTAssertTrue(StreamingServer.shouldLogPipeline(
            droppedFrames: 0, backlog: 0, verbose: false, secondsSinceLastLog: 15
        ))
        XCTAssertTrue(StreamingServer.shouldLogPipeline(
            droppedFrames: 0, backlog: 0, verbose: false, secondsSinceLastLog: 60
        ))
    }

    func testPipelineLogFiresImmediatelyOnDropsBacklogOrVerbose() {
        XCTAssertTrue(StreamingServer.shouldLogPipeline(
            droppedFrames: 1, backlog: 0, verbose: false, secondsSinceLastLog: 1
        ))
        XCTAssertTrue(StreamingServer.shouldLogPipeline(
            droppedFrames: 0, backlog: 3, verbose: false, secondsSinceLastLog: 1
        ))
        XCTAssertTrue(StreamingServer.shouldLogPipeline(
            droppedFrames: 0, backlog: 0, verbose: true, secondsSinceLastLog: 0
        ))
    }

    // MARK: - Video input offset cursor

    func testInputCursorReadsRelativeToOffsetWithoutCopying() {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.inputBuffer = Data([1, 2, 3, 4, 5])
        server.inputOffset = 0
        XCTAssertEqual(server.inputAvailableBytes, 5)
        XCTAssertEqual(server.inputByte(at: 0), 1)
        XCTAssertEqual(server.inputByte(at: 4), 5)
        XCTAssertEqual(Array(server.inputSlice(length: 3)), [1, 2, 3])

        server.consumeInputBytes(2)
        XCTAssertEqual(server.inputOffset, 2)
        XCTAssertEqual(server.inputAvailableBytes, 3)
        XCTAssertEqual(server.inputByte(at: 0), 3)
        XCTAssertEqual(Array(server.inputSlice(length: 3)), [3, 4, 5])
        XCTAssertEqual(Array(server.inputSlice(fromOffset: 1, length: 2)), [4, 5])

        // Appending after a partial consume keeps the cursor math honest.
        server.inputBuffer.append(Data([6, 7]))
        XCTAssertEqual(server.inputAvailableBytes, 5)
        XCTAssertEqual(server.inputByte(at: 4), 7)
        XCTAssertEqual(Array(server.inputSlice(length: 5)), [3, 4, 5, 6, 7])
    }

    func testInputCursorResetsBufferWhenFullyConsumed() {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.inputBuffer = Data([9, 8, 7])
        server.inputOffset = 0
        server.consumeInputBytes(1)
        server.consumeInputBytes(2)
        XCTAssertEqual(server.inputAvailableBytes, 0)
        XCTAssertEqual(server.inputBuffer.count, 0)
        XCTAssertEqual(server.inputOffset, 0)
    }

    func testInputCursorCompactsAtFourKiB() {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.inputBuffer = Data(repeating: 9, count: 5000) + Data([1, 2])
        server.inputOffset = 0
        server.consumeInputBytes(5000)
        XCTAssertEqual(server.inputOffset, 0, "a >= 4096 offset must compact immediately")
        XCTAssertEqual(server.inputBuffer.count, 2)
        XCTAssertEqual(server.inputAvailableBytes, 2)
        XCTAssertEqual(server.inputByte(at: 0), 1)
        XCTAssertEqual(server.inputByte(at: 1), 2)
    }

    func testInputCursorDoesNotCompactBelowFourKiB() {
        let server = StreamingServer(port: 0, controlPort: 0)
        server.inputBuffer = Data((0..<10).map { UInt8($0) })
        server.inputOffset = 0
        server.consumeInputBytes(3)
        XCTAssertEqual(server.inputOffset, 3)
        XCTAssertEqual(server.inputBuffer.count, 10)
        XCTAssertEqual(server.inputAvailableBytes, 7)
    }

    // MARK: - Annex-B single-copy conversion equivalence
    //
    // The reference walker (`appendAnnexBFrame`) keeps appending start codes
    // per NAL; the hot path copies the payload once and patches prefixes in
    // place. Both must agree byte-for-byte on well-formed input and on every
    // truncation shape, with a parameter-set header already in the buffer.

    private func avccPayload(nals: [[UInt8]]) -> [UInt8] {
        var payload: [UInt8] = []
        for nal in nals {
            let length = UInt32(nal.count)
            payload.append(UInt8((length >> 24) & 0xFF))
            payload.append(UInt8((length >> 16) & 0xFF))
            payload.append(UInt8((length >> 8) & 0xFF))
            payload.append(UInt8(length & 0xFF))
            payload.append(contentsOf: nal)
        }
        return payload
    }

    private func assertAnnexBPathsAgree(payload: [UInt8], header: [UInt8] = []) {
        var viaAppend = Data(header)
        var viaCopyPatch = Data(header)
        if payload.isEmpty {
            // Zero-length payloads never dereference the pointer; a dummy
            // non-nil address keeps the empty-Data baseAddress out of it.
            let dummy = UnsafeRawPointer(bitPattern: 16)!
            VideoEncoder.appendAnnexBFrame(from: dummy, totalLength: 0, into: &viaAppend)
            VideoEncoder.appendAnnexBFrameCopyPatch(from: dummy, totalLength: 0, into: &viaCopyPatch)
            XCTAssertEqual(viaCopyPatch, viaAppend, "contiguous copy-patch diverged from reference walk")
            XCTAssertEqual(Array(viaAppend), header)
            return
        }
        payload.withUnsafeBytes { raw in
            VideoEncoder.appendAnnexBFrame(from: raw.baseAddress!, totalLength: payload.count, into: &viaAppend)
        }
        payload.withUnsafeBytes { raw in
            VideoEncoder.appendAnnexBFrameCopyPatch(from: raw.baseAddress!, totalLength: payload.count, into: &viaCopyPatch)
        }
        XCTAssertEqual(viaCopyPatch, viaAppend, "contiguous copy-patch diverged from reference walk")

        let chunks = stride(from: 0, to: max(payload.count, 1), by: 3).map {
            Data(payload[$0..<min($0 + 3, payload.count)])
        }.filter { !$0.isEmpty }
        let blockBuffer = multiBlockBuffer(chunks.isEmpty ? [Data()] : chunks)
        var viaBlockCopy = Data(header)
        let copied = VideoEncoder.appendAnnexBFrameCopy(
            from: blockBuffer,
            totalLength: payload.count,
            into: &viaBlockCopy
        )
        XCTAssertTrue(copied)
        XCTAssertEqual(viaBlockCopy, viaAppend, "block-buffer copy diverged from reference walk")
    }

    func testAnnexBPathsAgreeOnWellFormedMultiNALPayload() {
        assertAnnexBPathsAgree(
            payload: avccPayload(nals: [[0x67, 0x42], [0x68, 0x01, 0x02], [0x65, 0x88, 0x99, 0xAA]]),
            header: [0x00, 0x00, 0x00, 0x01, 0x67, 0xAA]
        )
    }

    func testAnnexBPathsAgreeOnZeroLengthAndSingleNAL() {
        assertAnnexBPathsAgree(payload: avccPayload(nals: [[0x41, 0x9A]]))
        assertAnnexBPathsAgree(payload: avccPayload(nals: [[], [0x41]]))
    }

    func testAnnexBPathsAgreeOnEmptyPayload() {
        assertAnnexBPathsAgree(payload: [])
    }

    func testAnnexBPathsAgreeWhenLengthWordIsTruncated() {
        // One good NAL, then two dangling bytes with no room for a length.
        var payload = avccPayload(nals: [[0x65, 0x01]])
        payload.append(contentsOf: [0x00, 0x02])
        assertAnnexBPathsAgree(payload: payload)
    }

    func testAnnexBPathsAgreeWhenNALLengthExceedsRemaining() {
        // Length word claims 100 bytes; only 2 follow.
        let payload: [UInt8] = [0x00, 0x00, 0x00, 0x64, 0x65, 0x01]
        assertAnnexBPathsAgree(payload: payload)
    }

    func testAnnexBPathsAgreeWhenSecondNALIsCorrupt() {
        var payload = avccPayload(nals: [[0x67, 0x42, 0x00]])
        payload.append(contentsOf: [0x00, 0x00, 0x7F, 0xFF, 0x41])
        assertAnnexBPathsAgree(payload: payload)
    }

    func testAnnexBBlockCopyFailureRestoresDestination() {
        let buffer = multiBlockBuffer([Data([0, 0, 0, 1, 0x65])])
        var frameData = Data([0xAA, 0xBB])
        let copied = VideoEncoder.appendAnnexBFrameCopy(from: buffer, totalLength: 64, into: &frameData)
        XCTAssertFalse(copied, "copying past the buffer length must fail")
        XCTAssertEqual(Array(frameData), [0xAA, 0xBB], "a failed copy must leave the destination untouched")
    }

    private func multiBlockBuffer(_ chunks: [Data]) -> CMBlockBuffer {
        var buffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateEmpty(allocator: nil, capacity: 0, flags: 0, blockBufferOut: &buffer)
        XCTAssertEqual(createStatus, noErr)
        guard let buffer else {
            XCTFail("CMBlockBufferCreateEmpty returned no buffer")
            return multiBlockBuffer([Data([0])])
        }
        for chunk in chunks where !chunk.isEmpty {
            guard let owned = CFAllocatorAllocate(kCFAllocatorDefault, chunk.count, 0) else {
                XCTFail("CFAllocatorAllocate failed")
                continue
            }
            chunk.withUnsafeBytes { raw in
                memcpy(owned, raw.baseAddress!, chunk.count)
            }
            let appendStatus = CMBlockBufferAppendMemoryBlock(
                buffer,
                memoryBlock: owned,
                length: chunk.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: chunk.count,
                flags: 0
            )
            XCTAssertEqual(appendStatus, noErr)
        }
        return buffer
    }

    // MARK: - CF-level NotSync attachment parsing

    private func attachmentDictionary(values: [AnyObject]) -> CFDictionary? {
        var keyCallbacks = kCFTypeDictionaryKeyCallBacks
        var valueCallbacks = kCFTypeDictionaryValueCallBacks
        guard !values.isEmpty else {
            return CFDictionaryCreate(
                kCFAllocatorDefault, nil, nil, 0,
                &keyCallbacks, &valueCallbacks
            )
        }
        let key: CFString = kCMSampleAttachmentKey_NotSync
        let keyPointers: [UnsafeRawPointer?] = [unsafeBitCast(key, to: UnsafeRawPointer.self)]
        var valuePointers: [UnsafeRawPointer?] = []
        for value in values {
            valuePointers.append(unsafeBitCast(value, to: UnsafeRawPointer.self))
        }
        return keyPointers.withUnsafeBufferPointer { keys in
            valuePointers.withUnsafeBufferPointer { vals in
                CFDictionaryCreate(
                    kCFAllocatorDefault,
                    UnsafeMutablePointer(mutating: keys.baseAddress),
                    UnsafeMutablePointer(mutating: vals.baseAddress),
                    1,
                    &keyCallbacks, &valueCallbacks
                )
            }
        }
    }

    func testCFAttachmentAbsentKeyMeansSync() {
        XCTAssertTrue(VideoEncoder.isSyncSample(attachmentDictionary: nil))
        XCTAssertTrue(VideoEncoder.isSyncSample(attachmentDictionary: attachmentDictionary(values: [])))
    }

    func testCFAttachmentBooleanValuesDriveSyncDecision() {
        let notSyncFalse = attachmentDictionary(values: [kCFBooleanFalse])
        let notSyncTrue = attachmentDictionary(values: [kCFBooleanTrue])
        XCTAssertTrue(VideoEncoder.isSyncSample(attachmentDictionary: notSyncFalse))
        XCTAssertFalse(VideoEncoder.isSyncSample(attachmentDictionary: notSyncTrue))
    }

    func testCFAttachmentNonBooleanValueMeansNotSync() {
        // A CFString where the Boolean belongs is malformed input, and the
        // exact-type check must reject it rather than bridge-truthy it.
        let stringValue = attachmentDictionary(values: ["yes" as CFString])
        XCTAssertFalse(VideoEncoder.isSyncSample(attachmentDictionary: stringValue))
        // A CFNumber 0 is likewise not a Boolean, even though it bridges to
        // false through NSNumber.
        let numberValue = attachmentDictionary(values: [NSNumber(value: 0)])
        XCTAssertFalse(VideoEncoder.isSyncSample(attachmentDictionary: numberValue))
        let numberOne = attachmentDictionary(values: [NSNumber(value: 1)])
        XCTAssertFalse(VideoEncoder.isSyncSample(attachmentDictionary: numberOne))
    }

    // MARK: - WirelessTransportPressure explicit send-start timestamps

    func testCompleteSendWithExplicitStartDecrementsInFlight() {
        let generation = WirelessTransportPressure.reset(wireless: false)
        WirelessTransportPressure.setReady(generation: generation)
        let start = DispatchTime.now().uptimeNanoseconds
        WirelessTransportPressure.beginSend(generation: generation, bytes: 512, nowNs: start)
        XCTAssertEqual(WirelessTransportPressure.snapshotForTest().sendsInFlight, 1)

        WirelessTransportPressure.completeSend(
            generation: generation, bytes: 512,
            nowNs: start &+ 4_000_000, sendStartedNs: start
        )
        let snapshot = WirelessTransportPressure.snapshotForTest()
        XCTAssertEqual(snapshot.sendsInFlight, 0)
        XCTAssertEqual(snapshot.bytesInFlight, 0)
    }

    func testCompleteSendWithStartAfterNowDoesNotUnderflow() {
        let generation = WirelessTransportPressure.reset(wireless: false)
        WirelessTransportPressure.setReady(generation: generation)
        let start = DispatchTime.now().uptimeNanoseconds
        WirelessTransportPressure.beginSend(generation: generation, bytes: 100, nowNs: start)
        // Skewed clock pair: duration must clamp to zero, never trap or wrap.
        WirelessTransportPressure.completeSend(
            generation: generation, bytes: 100,
            nowNs: start, sendStartedNs: start &+ 10_000_000
        )
        XCTAssertEqual(WirelessTransportPressure.snapshotForTest().sendsInFlight, 0)
    }

    func testOutOfOrderCompletionsKeepInFlightAccountingExact() {
        let generation = WirelessTransportPressure.reset(wireless: false)
        WirelessTransportPressure.setReady(generation: generation)
        let firstStart = DispatchTime.now().uptimeNanoseconds
        WirelessTransportPressure.beginSend(generation: generation, bytes: 100, nowNs: firstStart)
        let secondStart = firstStart &+ 1_000_000
        WirelessTransportPressure.beginSend(generation: generation, bytes: 200, nowNs: secondStart)
        XCTAssertEqual(WirelessTransportPressure.snapshotForTest().sendsInFlight, 2)

        // The second send completes first, carrying its own start timestamp.
        WirelessTransportPressure.completeSend(
            generation: generation, bytes: 200,
            nowNs: secondStart &+ 2_000_000, sendStartedNs: secondStart
        )
        XCTAssertEqual(WirelessTransportPressure.snapshotForTest().sendsInFlight, 1)
        WirelessTransportPressure.completeSend(
            generation: generation, bytes: 100,
            nowNs: firstStart &+ 9_000_000, sendStartedNs: firstStart
        )
        let snapshot = WirelessTransportPressure.snapshotForTest()
        XCTAssertEqual(snapshot.sendsInFlight, 0)
        XCTAssertEqual(snapshot.bytesInFlight, 0)
    }

    // MARK: - VideoEncoder in-place update / suspend / resume (hardware-gated)

    private static func hasHardwareEncoder(width: Int, height: Int) -> Bool {
        var formatDescription: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264,
            width: Int32(width),
            height: Int32(height),
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else { return false }
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else { return false }
        VTCompressionSessionInvalidate(session)
        return true
    }

    private func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            ] as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }

    private func encodeOneFrame(_ encoder: VideoEncoder, width: Int, height: Int) throws {
        let delivered = expectation(description: "encoded frame delivered")
        let deliveredOnce = OSAllocatedUnfairLock(initialState: false)
        encoder.onEncodedFrame = { _, _, _, _ in
            let first = deliveredOnce.withLock { state -> Bool in
                guard !state else { return false }
                state = true
                return true
            }
            if first { delivered.fulfill() }
        }
        defer { encoder.onEncodedFrame = nil }
        guard let pixelBuffer = makePixelBuffer(width: width, height: height) else {
            throw XCTSkip("could not create a pixel buffer")
        }
        encoder.encode(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(
                value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
                timescale: 1_000_000
            )
        )
        wait(for: [delivered], timeout: 5)
    }

    func testBitrateOnlySettingsUpdateInPlaceAndUnchangedSettingsAreNoOp() throws {
        let width = 320, height = 192
        try XCTSkipUnless(Self.hasHardwareEncoder(width: width, height: height), "no hardware H.264 encoder")
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "SideScreen_exp_bitrate")
        defaults.removeObject(forKey: "SideScreen_exp_gop")
        defer {
            defaults.removeObject(forKey: "SideScreen_exp_bitrate")
            defaults.removeObject(forKey: "SideScreen_exp_gop")
        }
        let encoder = VideoEncoder(width: width, height: height, codec: .h264, bitrateMbps: 20, quality: "ultralow", frameRate: 30)
        guard let epochAtStart = encoder.liveSessionEpoch,
              let rateAtStart = encoder.liveRateControlForTesting else {
            throw XCTSkip("encoder session did not start")
        }
        XCTAssertEqual(rateAtStart.targetMbps, 20)

        // Resolved rate changes (20 -> 12) but session shape does not:
        // the live session is reprogrammed, not rebuilt.
        encoder.updateSettings(bitrateMbps: 8, quality: "low", gamingBoost: false)
        XCTAssertEqual(encoder.liveSessionEpoch, epochAtStart, "bitrate-only change must not rebuild the session")
        XCTAssertEqual(encoder.liveRateControlForTesting?.targetMbps, 12)
        XCTAssertEqual(encoder.liveRateControlForTesting?.peakMbps, 18)

        // Identical settings again: pure no-op, same session, same rates.
        encoder.updateSettings(bitrateMbps: 8, quality: "low", gamingBoost: false)
        XCTAssertEqual(encoder.liveSessionEpoch, epochAtStart)
        XCTAssertEqual(encoder.liveRateControlForTesting?.targetMbps, 12)

        try encodeOneFrame(encoder, width: width, height: height)
    }

    func testGOPShapeChangeForcesSessionRebuild() throws {
        let width = 320, height = 192
        try XCTSkipUnless(Self.hasHardwareEncoder(width: width, height: height), "no hardware H.264 encoder")
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "SideScreen_exp_bitrate")
        defaults.removeObject(forKey: "SideScreen_exp_gop")
        defer { defaults.removeObject(forKey: "SideScreen_exp_gop") }
        let encoder = VideoEncoder(width: width, height: height, codec: .h264, bitrateMbps: 20, quality: "ultralow", frameRate: 30)
        guard let epochAtStart = encoder.liveSessionEpoch else {
            throw XCTSkip("encoder session did not start")
        }
        // A GOP change alters session shape, which the in-place rate path
        // cannot express — a new session (new epoch) must be published.
        defaults.set(999, forKey: "SideScreen_exp_gop")
        encoder.updateSettings(bitrateMbps: 20, quality: "ultralow", gamingBoost: false)
        XCTAssertTrue(encoder.hasLiveSession)
        XCTAssertNotEqual(encoder.liveSessionEpoch, epochAtStart, "GOP shape change must rebuild the session")

        try encodeOneFrame(encoder, width: width, height: height)
    }

    func testSuspendReleasesSessionAndResumeRecreatesIt() throws {
        let width = 320, height = 192
        try XCTSkipUnless(Self.hasHardwareEncoder(width: width, height: height), "no hardware H.264 encoder")
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "SideScreen_exp_bitrate")
        defaults.removeObject(forKey: "SideScreen_exp_gop")
        defer {
            defaults.removeObject(forKey: "SideScreen_exp_bitrate")
            defaults.removeObject(forKey: "SideScreen_exp_gop")
        }
        let encoder = VideoEncoder(width: width, height: height, codec: .h264, bitrateMbps: 20, quality: "ultralow", frameRate: 30)
        guard let epochAtStart = encoder.liveSessionEpoch else {
            throw XCTSkip("encoder session did not start")
        }
        XCTAssertTrue(encoder.hasLiveSession)

        encoder.suspend()
        XCTAssertFalse(encoder.hasLiveSession, "suspend must release the compression session")
        XCTAssertTrue(encoder.isSuspendedForTesting)
        encoder.suspend()
        XCTAssertFalse(encoder.hasLiveSession, "double suspend must be idempotent")

        // Settings recorded while suspended apply at resume, without
        // resurrecting a session in between.
        encoder.updateSettings(bitrateMbps: 8, quality: "low", gamingBoost: false)
        XCTAssertFalse(encoder.hasLiveSession)

        encoder.resume()
        XCTAssertTrue(encoder.hasLiveSession)
        XCTAssertFalse(encoder.isSuspendedForTesting)
        XCTAssertNotEqual(encoder.liveSessionEpoch, epochAtStart)
        XCTAssertEqual(encoder.liveRateControlForTesting?.targetMbps, 12)

        // Double resume must not publish a second session.
        let epochAfterResume = encoder.liveSessionEpoch
        encoder.resume()
        XCTAssertEqual(encoder.liveSessionEpoch, epochAfterResume)

        try encodeOneFrame(encoder, width: width, height: height)
    }

    func testFailedPeakLimitUpdatePreservesPreviousPeakCap() {
        let failedPeak = VideoEncoder.applyInPlaceRateUpdate(
            currentPeakMbps: 30,
            requestedTargetMbps: 12,
            requestedPeakMbps: 18,
            setAverageBitRate: { _ in noErr },
            setDataRateLimits: { _ in kVTPropertyNotSupportedErr }
        )
        XCTAssertEqual(
            failedPeak,
            .applied(targetMbps: 12, peakMbps: 30, limitStatus: kVTPropertyNotSupportedErr),
            "rejected DataRateLimits must preserve the previous peak cap so future updates retry"
        )

        let succeeded = VideoEncoder.applyInPlaceRateUpdate(
            currentPeakMbps: 30,
            requestedTargetMbps: 12,
            requestedPeakMbps: 18,
            setAverageBitRate: { _ in noErr },
            setDataRateLimits: { _ in noErr }
        )
        XCTAssertEqual(succeeded, .applied(targetMbps: 12, peakMbps: 18, limitStatus: noErr))

        let failedAvg = VideoEncoder.applyInPlaceRateUpdate(
            currentPeakMbps: 30,
            requestedTargetMbps: 12,
            requestedPeakMbps: 18,
            setAverageBitRate: { _ in kVTParameterErr },
            setDataRateLimits: { _ in
                XCTFail("DataRateLimits must not be called when AverageBitRate fails")
                return noErr
            }
        )
        XCTAssertEqual(failedAvg, .averageRateFailed(kVTParameterErr))
    }

    func testStaleSessionEpochDeliveryIsSuppressedAfterRebuildAndSuspend() throws {
        let width = 320, height = 192
        try XCTSkipUnless(Self.hasHardwareEncoder(width: width, height: height), "no hardware H.264 encoder")
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "SideScreen_exp_gop")
        defer { defaults.removeObject(forKey: "SideScreen_exp_gop") }

        let encoder = VideoEncoder(width: width, height: height, codec: .h264, bitrateMbps: 20, quality: "ultralow", frameRate: 30)
        guard let initialEpoch = encoder.liveSessionEpoch else {
            throw XCTSkip("encoder session did not start")
        }
        var deliveredCount = 0
        encoder.onEncodedFrame = { _, _, _, _ in deliveredCount += 1 }
        defer { encoder.onEncodedFrame = nil }

        XCTAssertTrue(encoder.isCurrentSessionEpoch(initialEpoch))
        XCTAssertFalse(encoder.isCurrentSessionEpoch(0))
        XCTAssertTrue(encoder.deliverEncodedFrameIfCurrent(
            epoch: initialEpoch, data: Data([1]), timestamp: 1, isKeyframe: true, transportGeneration: 1
        ))
        XCTAssertEqual(deliveredCount, 1)

        // Force a rebuild so initialEpoch becomes stale.
        defaults.set(999, forKey: "SideScreen_exp_gop")
        encoder.updateSettings(bitrateMbps: 20, quality: "ultralow", gamingBoost: false)
        guard let rebuiltEpoch = encoder.liveSessionEpoch else {
            XCTFail("expected rebuilt session")
            return
        }
        XCTAssertNotEqual(rebuiltEpoch, initialEpoch)
        XCTAssertFalse(encoder.isCurrentSessionEpoch(initialEpoch))
        XCTAssertFalse(encoder.deliverEncodedFrameIfCurrent(
            epoch: initialEpoch, data: Data([2]), timestamp: 2, isKeyframe: false, transportGeneration: 1
        ), "stale callback from invalidated session must be dropped")
        XCTAssertEqual(deliveredCount, 1)

        XCTAssertTrue(encoder.deliverEncodedFrameIfCurrent(
            epoch: rebuiltEpoch, data: Data([3]), timestamp: 3, isKeyframe: true, transportGeneration: 1
        ))
        XCTAssertEqual(deliveredCount, 2)

        // Suspending invalidates the live session; deliveries for its epoch stop too.
        encoder.suspend()
        XCTAssertFalse(encoder.isCurrentSessionEpoch(rebuiltEpoch))
        XCTAssertFalse(encoder.deliverEncodedFrameIfCurrent(
            epoch: rebuiltEpoch, data: Data([4]), timestamp: 4, isKeyframe: false, transportGeneration: 1
        ))
        XCTAssertEqual(deliveredCount, 2)
    }

    func testColorSpacePrimaryChangeForcesSessionRebuild() throws {
        let width = 320, height = 192
        try XCTSkipUnless(Self.hasHardwareEncoder(width: width, height: height), "no hardware H.264 encoder")
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "SideScreen_exp_colorSpace")
        defer { defaults.removeObject(forKey: "SideScreen_exp_colorSpace") }

        let encoder = VideoEncoder(width: width, height: height, codec: .h264, bitrateMbps: 20, quality: "ultralow", frameRate: 30)
        guard let epochAtStart = encoder.liveSessionEpoch else {
            throw XCTSkip("encoder session did not start")
        }

        defaults.set("displayP3", forKey: "SideScreen_exp_colorSpace")
        encoder.updateSettings(bitrateMbps: 20, quality: "ultralow", gamingBoost: false)
        XCTAssertTrue(encoder.hasLiveSession)
        XCTAssertNotEqual(encoder.liveSessionEpoch, epochAtStart, "SDR color-primary change must rebuild the session")
    }

    func testScreenCapturePauseSuspendsAndResumeRecreatesEncoder() async throws {
        let width = 320, height = 192
        try XCTSkipUnless(Self.hasHardwareEncoder(width: width, height: height), "no hardware H.264 encoder")
        let capture = try await ScreenCapture()
        let encoder = VideoEncoder(width: width, height: height, codec: .h264, bitrateMbps: 20, quality: "ultralow", frameRate: 30)
        guard let initialEpoch = encoder.liveSessionEpoch else {
            throw XCTSkip("encoder session did not start")
        }
        capture.markSessionLiveForTests()
        capture.installEncoderForTests(encoder)
        defer { capture.stopStreaming() }

        capture.pauseForIdle()
        // Wait for pause's async Task to finish suspending the encoder.
        for _ in 0..<100 where !encoder.isSuspendedForTesting {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(encoder.isSuspendedForTesting, "idle pause must suspend VideoEncoder")
        XCTAssertFalse(encoder.hasLiveSession)

        // resumeFromIdle() must recreate the session synchronously before returning
        // so an immediate cached-frame replay has a live encoder.
        capture.resumeFromIdle()
        XCTAssertFalse(encoder.isSuspendedForTesting, "resume must recreate VideoEncoder synchronously")
        XCTAssertTrue(encoder.hasLiveSession)
        XCTAssertNotEqual(encoder.liveSessionEpoch, initialEpoch)

        // Rapid pause + immediate resume must never leave the encoder suspended.
        capture.pauseForIdle()
        capture.resumeFromIdle()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(encoder.isSuspendedForTesting)
        XCTAssertTrue(encoder.hasLiveSession)
    }

    func testDisplaySleepFencesInputSynchronouslyBeforeReturn() {
        let server = StreamingServer(port: 0, controlPort: 0)
        let genBefore = server.inputGenerationForTesting
        XCTAssertFalse(server.displaySuspendsInputForTesting)

        server.setDisplaySleeping(true)
        XCTAssertTrue(
            server.displaySuspendsInputForTesting,
            "displaySuspendsInput must flip synchronously before setDisplaySleeping returns"
        )
        XCTAssertEqual(server.inputGenerationForTesting, genBefore &+ 1)

        // Duplicate call is a no-op and must not bump inputGeneration again.
        server.setDisplaySleeping(true)
        XCTAssertEqual(server.inputGenerationForTesting, genBefore &+ 1)

        server.setDisplaySleeping(false)
        XCTAssertFalse(server.displaySuspendsInputForTesting)
        XCTAssertEqual(server.inputGenerationForTesting, genBefore &+ 2)
    }

    private static func hasHardwareHEVCEncoder(width: Int, height: Int) -> Bool {
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else { return false }
        VTCompressionSessionInvalidate(session)
        return true
    }

    func testHEVCMultiFrameEncodeAndCallbackEpochCheckNeverDeadlock() throws {
        // Real-time HEVC with MaxFrameDelayCount=0 can invoke the output
        // callback synchronously inside VTCompressionSessionEncodeFrame (or
        // block submission waiting on an in-flight callback). Regression test
        // proving the epoch fence uses its leaf lock and never re-enters
        // sessionLock.
        let width = 1280, height = 720
        try XCTSkipUnless(Self.hasHardwareHEVCEncoder(width: width, height: height), "no hardware HEVC encoder")
        let encoder = VideoEncoder(
            width: width,
            height: height,
            codec: .hevc,
            bitrateMbps: 100,
            quality: "ultralow",
            frameRate: 60
        )
        guard let initialEpoch = encoder.liveSessionEpoch else {
            throw XCTSkip("HEVC encoder session did not start")
        }
        guard let pixelBuffer = makePixelBuffer(width: width, height: height) else {
            throw XCTSkip("could not create a pixel buffer")
        }

        let targetFrames = 10
        let allDelivered = expectation(description: "all HEVC frames delivered without deadlock")
        let deliveredCount = OSAllocatedUnfairLock(initialState: 0)
        encoder.onEncodedFrame = { data, _, _, _ in
            XCTAssertFalse(data.isEmpty)
            // Must not deadlock even if invoked synchronously while encode()
            // holds sessionLock.
            XCTAssertTrue(encoder.isCurrentSessionEpoch(initialEpoch))
            XCTAssertEqual(encoder.liveSessionEpoch, initialEpoch)
            let count = deliveredCount.withLock { c -> Int in
                c += 1
                return c
            }
            if count == targetFrames {
                allDelivered.fulfill()
            }
        }
        defer { encoder.onEncodedFrame = nil }

        let baseUs = Int64(DispatchTime.now().uptimeNanoseconds / 1000)
        for i in 0..<targetFrames {
            encoder.encode(
                pixelBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(baseUs + Int64(i) * 16_667), timescale: 1_000_000)
            )
        }
        wait(for: [allDelivered], timeout: 5)

        // Verify suspend -> resume -> encode still succeeds cleanly after HEVC burst.
        encoder.suspend()
        XCTAssertNil(encoder.liveSessionEpoch)
        XCTAssertFalse(encoder.isCurrentSessionEpoch(initialEpoch))
        encoder.resume()
        guard let resumedEpoch = encoder.liveSessionEpoch else {
            XCTFail("expected live HEVC session after resume")
            return
        }
        XCTAssertNotEqual(resumedEpoch, initialEpoch)
        try encodeOneFrame(encoder, width: width, height: height)
    }

    // MARK: - Zero-copy EncodedFrameBuffer wire framing

    func testEncodedFrameBufferWirePacketMatchesWireContract() {
        let payload = Data([0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0xAA, 0xBB])
        var storage = Data(count: EncodedFrameBuffer.wireHeaderHeadroom)
        storage.append(payload)
        let baseFrame = EncodedFrameBuffer(storage: storage, payloadOffset: EncodedFrameBuffer.wireHeaderHeadroom)

        XCTAssertEqual(baseFrame.payloadByteCount, payload.count)
        XCTAssertEqual(baseFrame.payload, payload)
        XCTAssertTrue(baseFrame.hasHeadroom(forMetadata: true))
        XCTAssertTrue(baseFrame.hasHeadroom(forMetadata: false))

        let timestampNs: UInt64 = 0x0102_0304_0506_0708
        for isKeyframe in [false, true] {
            for usesMetadata in [false, true] {
                var frame = baseFrame
                let wirePacket = frame.makeWirePacketInPlace(
                    size: UInt32(payload.count),
                    timestamp: timestampNs,
                    isKeyframe: isKeyframe,
                    usesMetadata: usesMetadata
                )
                var expected = Data()
                var bigSize = UInt32(payload.count).bigEndian
                if usesMetadata {
                    expected.append(WireMessage.videoFrameWithMetadata)
                    withUnsafeBytes(of: &bigSize) { expected.append(contentsOf: $0) }
                    expected.append(isKeyframe ? 1 : 0)
                    var bigTs = timestampNs.bigEndian
                    withUnsafeBytes(of: &bigTs) { expected.append(contentsOf: $0) }
                } else {
                    expected.append(WireMessage.legacyVideoFrame)
                    withUnsafeBytes(of: &bigSize) { expected.append(contentsOf: $0) }
                }
                expected.append(payload)
                XCTAssertEqual(wirePacket, expected)
            }
        }

        // Buffers without reserved headroom must return nil so StreamingServer
        // uses the two-part batched fallback instead of copying.
        var unpadded = EncodedFrameBuffer(storage: payload, payloadOffset: 0)
        XCTAssertFalse(unpadded.hasHeadroom(forMetadata: true))
        XCTAssertFalse(unpadded.hasHeadroom(forMetadata: false))
        XCTAssertNil(
            unpadded.makeWirePacketInPlace(
                size: UInt32(payload.count),
                timestamp: timestampNs,
                isKeyframe: true,
                usesMetadata: true
            )
        )
    }

    func testOnEncodedPacketProvidesWireHeaderHeadroom() throws {
        let width = 640, height = 360
        let encoder = VideoEncoder(
            width: width,
            height: height,
            codec: .h264,
            bitrateMbps: 10,
            quality: "ultralow",
            frameRate: 60
        )
        guard encoder.liveSessionEpoch != nil else {
            throw XCTSkip("H.264 encoder session did not start")
        }
        guard let pixelBuffer = makePixelBuffer(width: width, height: height) else {
            throw XCTSkip("could not create a pixel buffer")
        }

        let gotPacket = expectation(description: "received zero-copy EncodedFrameBuffer")
        encoder.onEncodedPacket = { packet, timestampNs, isKeyframe, _ in
            XCTAssertEqual(packet.payloadOffset, EncodedFrameBuffer.wireHeaderHeadroom)
            XCTAssertGreaterThan(packet.payloadByteCount, 0)
            var mutablePacket = packet
            let wire = mutablePacket.makeWirePacketInPlace(
                size: UInt32(packet.payloadByteCount),
                timestamp: timestampNs,
                isKeyframe: isKeyframe,
                usesMetadata: true
            )
            XCTAssertNotNil(wire)
            XCTAssertEqual(wire?.count, 14 + packet.payloadByteCount)
            gotPacket.fulfill()
        }
        defer { encoder.onEncodedPacket = nil }

        encoder.encode(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: 1, timescale: 60)
        )
        wait(for: [gotPacket], timeout: 5)
    }

    func testSendBufferSamplingOnlyActiveWhenNeeded() {
        let usbGen = WirelessTransportPressure.reset(wireless: false)
        defer { WirelessTransportPressure.retire(generation: usbGen) }
        XCTAssertFalse(WirelessTransportPressure.needsSendBufferSampling(generation: usbGen))

        WirelessTransportPressure.setReady(generation: usbGen)
        WirelessTransportPressure.setUSBAdaptiveActive(generation: usbGen, active: false)
        XCTAssertFalse(WirelessTransportPressure.needsSendBufferSampling(generation: usbGen))

        WirelessTransportPressure.setUSBAdaptiveActive(generation: usbGen, active: true)
        XCTAssertTrue(WirelessTransportPressure.needsSendBufferSampling(generation: usbGen))

        let wifiGen = WirelessTransportPressure.reset(wireless: true)
        defer { WirelessTransportPressure.retire(generation: wifiGen) }
        XCTAssertFalse(WirelessTransportPressure.needsSendBufferSampling(generation: usbGen))
        XCTAssertFalse(WirelessTransportPressure.needsSendBufferSampling(generation: wifiGen))
        WirelessTransportPressure.setReady(generation: wifiGen)
        XCTAssertTrue(WirelessTransportPressure.needsSendBufferSampling(generation: wifiGen))
    }

    func testEncodedFrameHandoffPreservesPointerIdentityAcrossAsyncQueue() {
        let payloadSize = 64 * 1024
        var storage = Data(count: EncodedFrameBuffer.wireHeaderHeadroom + payloadSize)
        storage[EncodedFrameBuffer.wireHeaderHeadroom] = 0x42
        let originalPtr = storage.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
        XCTAssertNotEqual(originalPtr, 0)

        let handoff = EncodedFrameHandoff(
            EncodedFrameBuffer(storage: storage, payloadOffset: EncodedFrameBuffer.wireHeaderHeadroom)
        )
        // Release the caller's copy so the handoff box owns the sole reference,
        // matching VideoEncoder -> StreamingServer.sendPacket.
        storage = Data()

        let queue = DispatchQueue(label: "EncodedFrameHandoffTest")
        let done = expectation(description: "async wire framing completed zero-copy")
        queue.async {
            guard var owned = handoff.take() else {
                XCTFail("expected frame from handoff")
                done.fulfill()
                return
            }
            XCTAssertNil(handoff.take(), "move-once handoff must return nil on second take")
            let wire = owned.makeWirePacketInPlace(
                size: UInt32(payloadSize),
                timestamp: 123_456,
                isKeyframe: true,
                usesMetadata: true
            )
            let wirePtr = wire?.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
            XCTAssertEqual(
                wirePtr,
                originalPtr,
                "in-place wire framing after move-once handoff must not trigger Data COW reallocation"
            )
            XCTAssertEqual(wire?.first, WireMessage.videoFrameWithMetadata)
            XCTAssertEqual(wire?[14], 0x42)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testEncodedFrameBufferSupportsNonZeroStartIndexSlice() {
        var backing = Data([0xEE, 0xFF, 0xDD, 0xCC])
        backing.append(Data(count: EncodedFrameBuffer.wireHeaderHeadroom))
        let payload = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x99])
        backing.append(payload)
        let slice = backing[4..<backing.endIndex]
        XCTAssertEqual(slice.startIndex, 4)

        var frame = EncodedFrameBuffer(storage: slice, payloadOffset: EncodedFrameBuffer.wireHeaderHeadroom)
        XCTAssertEqual(frame.payload, payload)

        let legacyWire = frame.makeWirePacketInPlace(
            size: UInt32(payload.count),
            timestamp: 99,
            isKeyframe: false,
            usesMetadata: false
        )
        XCTAssertEqual(legacyWire?.count, 5 + payload.count)
        XCTAssertEqual(legacyWire?.first, WireMessage.legacyVideoFrame)
        XCTAssertEqual(legacyWire?.suffix(payload.count), payload)

        let metadataWire = frame.makeWirePacketInPlace(
            size: UInt32(payload.count),
            timestamp: 99,
            isKeyframe: true,
            usesMetadata: true
        )
        XCTAssertEqual(metadataWire?.count, 14 + payload.count)
        XCTAssertEqual(metadataWire?.first, WireMessage.videoFrameWithMetadata)
        XCTAssertEqual(metadataWire?.suffix(payload.count), payload)
    }
}
