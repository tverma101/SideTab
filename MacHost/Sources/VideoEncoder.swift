import Foundation
import VideoToolbox
import CoreMedia
import os

/// VUI colour signalling for the encode session.
///
/// ScreenCapture drives `SCStreamConfiguration.colorSpaceName` from
/// `SideScreen_exp_colorSpace`, so the captured pixels are matrix-converted for
/// the primaries named there. Android's CfL shader applies a hard-coded BT.709
/// matrix, so a wider-gamut stream that is NOT signalled is displayed with the
/// wrong matrix. BT.709 is the one case where saying nothing is correct:
/// VideoToolbox already infers it.
enum EncodedColorProfile {
    enum Primaries {
        case bt709
        case p3D65
        case bt2020
    }

    /// EXP-FORK knob (absent = BT.709, the production default).
    ///   SideScreen_exp_colorSpace "displayP3" | "bt2020" | "srgb"
    static var capturePrimaries: Primaries {
        switch UserDefaults.standard.string(forKey: "SideScreen_exp_colorSpace") {
        case "displayP3": return .p3D65
        case "bt2020": return .bt2020
        default: return .bt709
        }
    }

    /// The SCStreamConfiguration.colorSpaceName the active primaries imply.
    /// ScreenCapture should read this instead of repeating the key switch, so
    /// the key has exactly one owner.
    static var cgColorSpaceName: CFString? {
        switch capturePrimaries {
        case .bt709: return nil
        case .p3D65: return "kCGColorSpaceDisplayP3" as CFString
        case .bt2020: return "kCGColorSpaceITUR_2020" as CFString
        }
    }

    /// Writes the VUI. `hdr` means the frames really are 10-bit PQ/BT.2020, in
    /// which case it overrides the SDR primaries (the HDR path is by
    /// definition BT.2020). For H.264 SDR BT.709 we also write explicit BT.709
    /// VUI tags because VideoToolbox omits colorimetry on AVC otherwise and
    /// Android AVC decoders can fall back to BT.601. Returns true when
    /// anything was written.
    @discardableResult
    static func apply(
        to session: VTCompressionSession,
        hdr: Bool,
        sdrPrimaries: Primaries = capturePrimaries,
        codec: StreamCodec = .hevc
    ) -> Bool {
        let primaries: CFString
        let transfer: CFString
        let matrix: CFString
        if hdr {
            primaries = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            transfer = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
            matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        } else {
            switch sdrPrimaries {
            case .bt709:
                guard codec == .h264 else { return false }
                primaries = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
                transfer = kCMFormatDescriptionTransferFunction_ITU_R_709_2
                matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
            case .p3D65:
                // P3-D65 primaries carried on the 709 transfer/matrix: the
                // receiver still applies the 709 YCbCr matrix it already has.
                primaries = kCMFormatDescriptionColorPrimaries_P3_D65
                transfer = kCMFormatDescriptionTransferFunction_ITU_R_709_2
                matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
            case .bt2020:
                primaries = kCMFormatDescriptionColorPrimaries_ITU_R_2020
                transfer = kCMFormatDescriptionTransferFunction_ITU_R_709_2
                matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
            }
        }
        let primaryStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: primaries)
        let transferStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: transfer)
        let matrixStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: matrix)
        debugLog("VUI: primaries=\(primaries) transfer=\(transfer) matrix=\(matrix) (status \(primaryStatus)/\(transferStatus)/\(matrixStatus))")
        return true
    }
}

/// Encoded Annex-B video payload with optional leading headroom reserved for
/// the StreamingServer wire header (14-byte metadata or 5-byte legacy). When
/// `payloadOffset >= headerLength`, `StreamingServer` writes the wire header
/// directly in place and submits one contiguous `Data` with zero extra copies,
/// zero header allocation, and one `NWConnection.send` call.
struct EncodedFrameBuffer {
    static let wireHeaderHeadroom = 14

    var storage: Data
    let payloadOffset: Int

    init(storage: Data, payloadOffset: Int = 0) {
        self.storage = storage
        self.payloadOffset = payloadOffset
    }

    var payloadByteCount: Int {
        max(0, storage.count - payloadOffset)
    }

    /// Raw Annex-B payload bytes without leading wire headroom.
    var payload: Data {
        guard payloadOffset > 0 else { return storage }
        guard payloadOffset < storage.count else { return Data() }
        let start = storage.index(storage.startIndex, offsetBy: payloadOffset)
        return storage.subdata(in: start..<storage.endIndex)
    }

    func hasHeadroom(forMetadata usesMetadata: Bool) -> Bool {
        let headerLength = usesMetadata ? 14 : 5
        return payloadOffset >= headerLength && storage.count >= payloadOffset
    }

    /// Writes the wire header directly into reserved leading headroom when
    /// available and returns the wire-ready `Data` (zero copy when `storage`
    /// is uniquely referenced). Callers with `payloadOffset == 0` should check
    /// `hasHeadroom(forMetadata:)` if they prefer a scatter/batch send over
    /// concatenating into a new buffer.
    mutating func makeWirePacketInPlace(
        size: UInt32,
        timestamp: UInt64,
        isKeyframe: Bool,
        usesMetadata: Bool
    ) -> Data? {
        let headerLength = usesMetadata ? 14 : 5
        guard payloadOffset >= headerLength, storage.count >= payloadOffset else { return nil }
        let headerStart = payloadOffset - headerLength
        storage.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let dst = base.assumingMemoryBound(to: UInt8.self).advanced(by: headerStart)
            var bigSize = Int32(bitPattern: size).bigEndian
            if usesMetadata {
                dst[0] = WireMessage.videoFrameWithMetadata
                memcpy(dst.advanced(by: 1), &bigSize, 4)
                dst[5] = isKeyframe ? 1 : 0
                var bigTs = timestamp.bigEndian
                memcpy(dst.advanced(by: 6), &bigTs, 8)
            } else {
                dst[0] = WireMessage.legacyVideoFrame
                memcpy(dst.advanced(by: 1), &bigSize, 4)
            }
        }
        guard headerStart == 0 else {
            let start = storage.index(storage.startIndex, offsetBy: headerStart)
            return storage[start..<storage.endIndex]
        }
        return storage
    }
}

/// Single-producer, single-consumer move-once handoff box so an async queue
/// closure drops its own retain on `EncodedFrameBuffer.storage` before
/// `makeWirePacketInPlace` mutates the reserved leading header bytes. Capturing
/// `EncodedFrameBuffer` directly in an escaping closure keeps the `Data`
/// buffer's refcount >= 2 for the duration of the closure call, triggering
/// copy-on-write on every frame.
final class EncodedFrameHandoff: @unchecked Sendable {
    private var frame: EncodedFrameBuffer?

    init(_ frame: EncodedFrameBuffer) {
        self.frame = frame
    }

    func take() -> EncodedFrameBuffer? {
        let taken = frame
        frame = nil
        return taken
    }
}

class VideoEncoder {
    /// kVTCompressionPropertyKey_AverageBitRate is a CFNumber<SInt32>, so a
    /// target above Int32.max fails the property set silently and 0 or negative
    /// makes VideoToolbox drop the rate control. Everything that reaches the
    /// session goes through `EncoderRateControlPolicy`.
    static let bitrateFloorMbps = EncoderRateControlPolicy.floorMbps
    static let bitrateCeilingMbps = EncoderRateControlPolicy.ceilingMbps

    private struct SessionConfig: Equatable {
        var bitrateMbps: Int
        var quality: String
        var gamingBoost: Bool
        var frameRate: Int
    }

    private struct EncoderState {
        var pendingForceKeyframe = false
        var encodeCalls: UInt64 = 0
        var encodeErrors: UInt64 = 0
        var encodedOutputs: UInt64 = 0
        var pressureSkips: UInt64 = 0
        var colorimetryMismatches: UInt64 = 0
        /// True between `suspend()` and `resume()`: no session is published
        /// and `updateSettings` only records the new config for `resume()`
        /// to build with, instead of resurrecting a session another owner
        /// deliberately released.
        var suspended = false
        var config: SessionConfig
        /// The VT output callback is documented to run on another thread, so the
        /// sinks are read under the same lock that publishes them.
        var onEncodedFrame: ((Data, UInt64, Bool, UInt64) -> Void)?
        var onEncodedPacket: ((EncodedFrameBuffer, UInt64, Bool, UInt64) -> Void)?
    }

    /// The session handle is swapped by the settings thread while the encode
    /// queue is calling into it, so every read, write and teardown of the handle
    /// happens under this lock. `hdrSignalled` is the VUI state of the session
    /// that is currently published, used to detect frames that do not match it.
    /// The resolved configuration the published session was actually built
    /// with. `updateSettings` compares a freshly resolved parameter set
    /// against this cache to choose between the no-op, in-place rate update
    /// and full-rebuild paths without rebuilding a session to find out.
    /// `epoch` identifies the session instance: an in-place rate update
    /// keeps it, a rebuild increments it.
    private struct SessionHandle: @unchecked Sendable {
        let session: VTCompressionSession
        let hdrSignalled: Bool
        let sdrPrimaries: EncodedColorProfile.Primaries
        var targetMbps: Int
        var peakMbps: Int
        let codec: StreamCodec
        let width: Int
        let height: Int
        let frameRate: Int
        let profile: CFString
        let gopFrames: Int
        let keyFrameIntervalDurationSeconds: Double
        let allowFrameReordering: Bool
        let epoch: UInt64
        var lastSafetyAttemptNs: UInt64? = nil
    }

    private let nextSessionEpoch = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// Serializes `updateSettings`/`suspend`/`resume` against each other.
    /// `encode()` never takes it — the session lock already orders a submit
    /// against a swap — so the hot path is unaffected.
    private let sessionLifecycleLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private let width: Int
    private let height: Int
    let codec: StreamCodec
    private let maxBitrateMbps: Int?
    private let wireless: Bool
    /// True only when this encoder serves a >60 Hz USB stream where
    /// `USBAdaptiveLoadController` can actually be active. Immutable per
    /// encoder instance so `encodingOutputCallback` skips the adaptive-USB
    /// encode-age lock completely on 60 Hz USB and wireless sessions.
    fileprivate let mayUseUSBAdaptiveLoad: Bool
    /// Cached once per encoder instance to avoid synchronized UserDefaults reads
    /// on the 60–120 Hz hot path.
    private let hdrEnabled: Bool
    /// Pre-bridged CFDictionary for forced keyframes so the encode path does
    /// not bridge a fresh Swift dictionary on every IDR request.
    private static let forceKeyframeProperties: CFDictionary = [
        kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue as Any
    ] as CFDictionary

    private let stateLock = OSAllocatedUnfairLock(
        initialState: EncoderState(config: SessionConfig(bitrateMbps: 20, quality: "medium", gamingBoost: false, frameRate: 60))
    )
    private let sessionLock = OSAllocatedUnfairLock<SessionHandle?>(initialState: nil)
    /// Epoch of the currently published compression session, or 0 when none is
    /// live. Stored in its own leaf lock (NEVER held across VideoToolbox C
    /// calls) so `encodingOutputCallback` can fence stale frames safely even
    /// when `VTCompressionSessionEncodeFrame` invokes the output callback
    /// synchronously or blocks waiting on a callback thread while `encode()`
    /// holds `sessionLock`.
    private let activeSessionEpoch = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// Fixed table of frames VideoToolbox has accepted but not called back.
    /// The sourceFrameRefcon stays a single integer (no per-frame allocation);
    /// the transport generation and HDR lease live here so a late callback can
    /// be charged to the connection that submitted the frame.
    private struct SubmittedFrame {
        var serial: UInt64 = 0
        var transportGeneration: UInt64 = 0
        var hdrLeaseID: UInt64 = 0
        /// Epoch of the session the frame was submitted to, stamped inside
        /// `sessionLock` at submit time. 0 means "inserted, not yet
        /// submitted": its owner still holds the lease locally and releases
        /// it itself (no-session path) or stamps it against the next
        /// session, so an orphan drain must never touch epoch-0 slots.
        var epoch: UInt64 = 0
    }

    private struct SubmittedFrameTable {
        static let capacity = 64
        var nextSerial: UInt64 = 1
        var slots = [SubmittedFrame](repeating: SubmittedFrame(), count: SubmittedFrameTable.capacity)

        mutating func insert(generation: UInt64, leaseID: UInt64?) -> (serial: UInt64, displacedLeaseID: UInt64) {
            let serial = nextSerial
            nextSerial &+= 1
            if nextSerial == 0 { nextSerial = 1 }
            let index = Int(serial % UInt64(Self.capacity))
            let displaced = slots[index]
            let displacedLeaseID = displaced.serial == 0 ? 0 : displaced.hdrLeaseID
            slots[index] = SubmittedFrame(
                serial: serial,
                transportGeneration: generation,
                hdrLeaseID: leaseID ?? 0
            )
            return (serial, displacedLeaseID)
        }

        mutating func take(serial: UInt64) -> SubmittedFrame? {
            let index = Int(serial % UInt64(Self.capacity))
            guard slots[index].serial == serial else { return nil }
            let frame = slots[index]
            slots[index] = SubmittedFrame()
            return frame
        }

        mutating func drainLeaseIDs() -> [UInt64] {
            var leaseIDs: [UInt64] = []
            for i in slots.indices where slots[i].serial != 0 {
                if slots[i].hdrLeaseID != 0 {
                    leaseIDs.append(slots[i].hdrLeaseID)
                }
                slots[i] = SubmittedFrame()
            }
            return leaseIDs
        }

        /// Stamps the session epoch a frame was actually submitted to. Called
        /// from `encode()` inside `sessionLock`, so the stamp and the
        /// VideoToolbox submission are atomic against a session swap.
        mutating func stamp(serial: UInt64, epoch: UInt64) {
            let index = Int(serial % UInt64(Self.capacity))
            if slots[index].serial == serial {
                slots[index].epoch = epoch
            }
        }

        /// Releases leases whose frames were submitted to a session that is
        /// no longer active (it was invalidated, so no output callback will
        /// ever free them). Slots stamped with `activeEpoch` belong to the
        /// live session and stay; unstamped slots (epoch 0) are skipped —
        /// their submitters have not reached VideoToolbox yet and own the
        /// release themselves. A nil `activeEpoch` drains every stamped
        /// frame (suspend: no session remains).
        mutating func drainOrphanedLeaseIDs(activeEpoch: UInt64?) -> [UInt64] {
            var leaseIDs: [UInt64] = []
            for i in slots.indices where slots[i].serial != 0 && slots[i].epoch != 0 && slots[i].epoch != activeEpoch {
                if slots[i].hdrLeaseID != 0 {
                    leaseIDs.append(slots[i].hdrLeaseID)
                }
                slots[i] = SubmittedFrame()
            }
            return leaseIDs
        }
    }

    private let submittedFrames = OSAllocatedUnfairLock(initialState: SubmittedFrameTable())

    /// data, timestamp, isKeyframe, submitted transport generation
    var onEncodedFrame: ((Data, UInt64, Bool, UInt64) -> Void)? {
        get { stateLock.withLock { $0.onEncodedFrame } }
        set { stateLock.withLock { $0.onEncodedFrame = newValue } }
    }

    /// Zero-copy wire-headroom sink used by `ScreenCapture -> StreamingServer`.
    var onEncodedPacket: ((EncodedFrameBuffer, UInt64, Bool, UInt64) -> Void)? {
        get { stateLock.withLock { $0.onEncodedPacket } }
        set { stateLock.withLock { $0.onEncodedPacket = newValue } }
    }

    fileprivate var prefersPacketHeadroom: Bool {
        stateLock.withLock { $0.onEncodedPacket != nil }
    }

    init(width: Int, height: Int, codec: StreamCodec = .hevc, bitrateMbps: Int = 20, quality: String = "ultralow", gamingBoost: Bool = false, frameRate: Int = 60, maxBitrateMbps: Int? = nil, wireless: Bool = false) {
        self.width = width
        self.height = height
        self.codec = codec
        // gamingBoost = the "ultralow" bitrate preset (6/9 Mbps bounded): the
        // bounded-frame-size profile that keeps encode time flat under motion
        // (the old gamingBoost overrides were no-ops once Quality took over
        // rate control — audit Entry S).
        let safeFrameRate = max(1, min(frameRate, 240))
        let initialConfig = SessionConfig(
            bitrateMbps: bitrateMbps,
            quality: gamingBoost ? "ultralow" : quality,
            gamingBoost: gamingBoost,
            frameRate: safeFrameRate
        )
        stateLock.withLock { $0.config = initialConfig }
        self.maxBitrateMbps = maxBitrateMbps.map { max(Self.bitrateFloorMbps, $0) }
        self.wireless = wireless
        self.mayUseUSBAdaptiveLoad = !wireless && safeFrameRate > 60
        // Only HEVC sessions can carry the 10-bit PQ path; an AVC session
        // never receives pooled 10-bit buffers, so skip the per-frame lease
        // lookup there.
        self.hdrEnabled = HDRConverter.isSessionEnabled && codec == .hevc
        let initialSession = makeConfiguredSession(for: initialConfig)
        sessionLock.withLock {
            $0 = initialSession
            activeSessionEpoch.withLock { $0 = initialSession?.epoch ?? 0 }
        }
    }

    /// Applies a settings change at the cheapest level that takes effect:
    ///
    /// 1. Resolved config and rate control unchanged — no-op. VideoToolbox
    ///    keeps the session it has; nothing is rebuilt or reprogrammed.
    /// 2. Only the resolved average/peak bitrate changed (same codec,
    ///    dimensions, frame rate, HDR signalling, profile and GOP) — the two
    ///    rate properties are written to the live session in place under
    ///    `sessionLock`. Deliberate user changes apply immediately; the 1 s
    ///    throttle in `reduceBitrateForOversizedFrame` guards only the
    ///    automatic oversized-frame recovery, never the user.
    /// 3. Anything else — a full session rebuild, swapped in under
    ///    `sessionLock`. The outgoing session is invalidated rather than
    ///    drained with `CompleteFrames`: completing it would emit every
    ///    pending frame at the stale rate into a stream that has already
    ///    moved on. Frames submitted to it never call back, so their HDR
    ///    leases are drained explicitly (epoch-scoped, like `deinit`).
    func updateSettings(bitrateMbps: Int, quality: String, gamingBoost: Bool) {
        sessionLifecycleLock.withLock { _ in
            let newConfig = stateLock.withLock { state -> SessionConfig in
                let config = SessionConfig(
                    bitrateMbps: bitrateMbps,
                    quality: gamingBoost ? "ultralow" : quality,
                    gamingBoost: gamingBoost,
                    frameRate: state.config.frameRate
                )
                state.config = config
                return config
            }
            let params = buildParams(for: newConfig)
            let suspended = stateLock.withLock { $0.suspended }
            // While suspended there is no session to reprogram and building
            // one would defeat the release; `resume()` builds with the
            // config recorded above.
            guard !suspended else { return }

            enum FastPath { case noOp, updatedInPlace, needsRebuild }
            let fastPath: FastPath = sessionLock.withLock { handle -> FastPath in
                guard var current = handle else { return .needsRebuild }
                let shapeUnchanged = current.hdrSignalled == params.hdrSignalled
                    && (params.hdrSignalled || current.sdrPrimaries == params.sdrPrimaries)
                    && CFEqual(current.profile, params.profile)
                    && current.gopFrames == params.gopFrames
                    && current.allowFrameReordering == params.allowFrameReordering
                    && current.keyFrameIntervalDurationSeconds == params.keyFrameIntervalDurationSeconds
                    && current.frameRate == newConfig.frameRate
                    && current.codec == codec
                    && current.width == width
                    && current.height == height
                guard shapeUnchanged else { return .needsRebuild }
                let resolution = params.resolution
                if current.targetMbps == resolution.targetMbps && current.peakMbps == resolution.peakMbps {
                    return .noOp
                }
                let result = Self.applyInPlaceRateUpdate(
                    currentPeakMbps: current.peakMbps,
                    requestedTargetMbps: resolution.targetMbps,
                    requestedPeakMbps: resolution.peakMbps,
                    setAverageBitRate: {
                        VTSessionSetProperty(current.session, key: kVTCompressionPropertyKey_AverageBitRate, value: $0)
                    },
                    setDataRateLimits: {
                        VTSessionSetProperty(current.session, key: kVTCompressionPropertyKey_DataRateLimits, value: $0)
                    }
                )
                switch result {
                case let .averageRateFailed(rateStatus):
                    debugLog("In-place bitrate update failed (status=\(rateStatus)) — rebuilding session")
                    return .needsRebuild
                case let .applied(targetMbps, peakMbps, limitStatus):
                    current.targetMbps = targetMbps
                    current.peakMbps = peakMbps
                    handle = current
                    if limitStatus == noErr {
                        debugLog("Rate control updated in place: avg=\(targetMbps)Mbps cap=\(peakMbps)Mbps/1s")
                    } else {
                        debugLog("In-place peak limit rejected (status=\(limitStatus)) — keeping previous cap \(peakMbps)Mbps/1s")
                    }
                    return .updatedInPlace
                }
            }
            switch fastPath {
            case .noOp, .updatedInPlace:
                return
            case .needsRebuild:
                break
            }

            // A failed allocation must not take the working session down with
            // it. Publishing nil would make every later encode() take the
            // `.noSession` path and drop frames silently — one transient
            // VideoToolbox allocation failure would leave the tablet black
            // until the app restarted, with no retry path back to a live
            // session.
            guard let created = makeConfiguredSession(for: newConfig, params: params) else {
                debugLog("VideoToolbox session rebuild failed — keeping the current session")
                return
            }
            // Swap first, invalidate second: any encode that is already
            // inside VTCompressionSessionEncodeFrame has finished by the
            // time this returns, so the outgoing session can be invalidated
            // without another thread being inside it.
            let outgoing = sessionLock.withLock { current -> SessionHandle? in
                let outgoing = current
                current = created
                activeSessionEpoch.withLock { $0 = created.epoch }
                return outgoing
            }
            if let previous = outgoing {
                VTCompressionSessionInvalidate(previous.session)
                // The old session's pending frames will never call back, so
                // their HDR leases are orphaned here — epoch-scoped so a
                // frame already submitted to the new session keeps its lease
                // until its own callback releases it.
                for leaseID in submittedFrames.withLock({ $0.drainOrphanedLeaseIDs(activeEpoch: created.epoch) }) {
                    HDRConverter.release(leaseID: leaseID)
                }
            }
        }
    }

    /// Releases the compression session so a paused/idle stream stops pinning
    /// its VideoToolbox hardware pools in unified memory. Frames already
    /// submitted to the session never call back after invalidation, so their
    /// HDR leases are drained here; `encode()` calls that arrive while
    /// suspended take the existing `.noSession` path and release their own
    /// lease. Idempotent, and safe to race with `encode()`.
    func suspend() {
        sessionLifecycleLock.withLock { _ in
            let wasSuspended = stateLock.withLock { state -> Bool in
                let was = state.suspended
                state.suspended = true
                return was
            }
            let outgoing = sessionLock.withLock { current -> SessionHandle? in
                let outgoing = current
                current = nil
                activeSessionEpoch.withLock { $0 = 0 }
                return outgoing
            }
            if let outgoing {
                VTCompressionSessionInvalidate(outgoing.session)
            }
            for leaseID in submittedFrames.withLock({ $0.drainOrphanedLeaseIDs(activeEpoch: nil) }) {
                HDRConverter.release(leaseID: leaseID)
            }
            if !wasSuspended {
                debugLog("VideoToolbox encoder suspended — session released")
            }
        }
    }

    /// Recreates the session released by `suspend()` from the latest recorded
    /// config. A second `resume()` while a session is live is a no-op, so
    /// concurrent lifecycle callers cannot publish (and leak) two sessions.
    /// If creation fails the encoder stays suspended and a later `resume()`
    /// retries.
    func resume() {
        sessionLifecycleLock.withLock { _ in
            guard sessionLock.withLock({ $0 == nil }) else { return }
            stateLock.withLock { $0.suspended = false }
            let config = stateLock.withLock { $0.config }
            guard let created = makeConfiguredSession(for: config) else {
                stateLock.withLock { $0.suspended = true }
                debugLog("VideoToolbox encoder resume failed — session will retry on next resume")
                return
            }
            let published = sessionLock.withLock { current -> Bool in
                guard current == nil else { return false }
                current = created
                activeSessionEpoch.withLock { $0 = created.epoch }
                return true
            }
            if published {
                debugLog("VideoToolbox encoder resumed — session recreated")
            } else {
                // Another publisher won the swap; never leak the duplicate.
                VTCompressionSessionInvalidate(created.session)
            }
        }
    }

    /// Reduce the live target before retrying a USB frame that exceeded the
    /// client's size limit. The next encoder session uses the saved setting.
    @discardableResult
    func reduceBitrateForOversizedFrame(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Int? {
        guard !wireless else { return nil }
        let reducedTarget = sessionLock.withLock { handle -> Int? in
            guard var current = handle else { return nil }
            if let last = current.lastSafetyAttemptNs,
               nowNs < last || nowNs - last < 1_000_000_000 { return nil }
            let next = min(100, max(6, current.targetMbps / 2))
            guard next < current.targetMbps else { return nil }
            handle?.lastSafetyAttemptNs = nowNs

            let nextPeak = next + next / 2
            let result = Self.applyInPlaceRateUpdate(
                currentPeakMbps: current.peakMbps,
                requestedTargetMbps: next,
                requestedPeakMbps: nextPeak,
                setAverageBitRate: {
                    VTSessionSetProperty(current.session, key: kVTCompressionPropertyKey_AverageBitRate, value: $0)
                },
                setDataRateLimits: {
                    VTSessionSetProperty(current.session, key: kVTCompressionPropertyKey_DataRateLimits, value: $0)
                }
            )
            switch result {
            case let .averageRateFailed(status):
                debugLog("USB oversized-frame recovery: rate change failed (status=\(status))")
                return nil
            case let .applied(targetMbps, peakMbps, limitStatus):
                if limitStatus != noErr {
                    debugLog("USB oversized-frame recovery: peak limit rejected (status=\(limitStatus)) — keeping previous cap \(peakMbps)Mbps/1s")
                }
                current.targetMbps = targetMbps
                current.peakMbps = peakMbps
                current.lastSafetyAttemptNs = nowNs
                handle = current
                return targetMbps
            }
        }
        if let reducedTarget {
            debugLog("USB oversized-frame recovery: encoder target limited to \(reducedTarget)Mbps")
        }
        return reducedTarget
    }

    /// Force the next encoded frame to be an IDR (sync) frame.
    /// Used when a fresh client connects so its decoder can start immediately
    /// instead of waiting up to one full GOP for the next scheduled keyframe.
    func requestKeyframe() {
        stateLock.withLock { $0.pendingForceKeyframe = true }
    }

    /// True while an IDR was requested and no later `encode` has consumed it.
    /// Does not clear the request — `encode` is the only consumer, so capture
    /// can decide to submit a clean frame without losing the force flag.
    var hasPendingKeyframe: Bool {
        stateLock.withLock { $0.pendingForceKeyframe }
    }

    /// Removes the in-flight record for `serial` and returns the generation
    /// captured at submit time, any HDR lease the callback must free, and the
    /// session epoch the frame was submitted to.
    fileprivate func takeSubmittedFrame(serial: UInt64) -> (transportGeneration: UInt64, hdrLeaseID: UInt64, sessionEpoch: UInt64)? {
        guard let frame = submittedFrames.withLock({ $0.take(serial: serial) }) else { return nil }
        return (frame.transportGeneration, frame.hdrLeaseID, frame.epoch)
    }

    /// True only while `epoch` still matches the currently published
    /// compression session. Reads the leaf `activeSessionEpoch` lock (never
    /// `sessionLock`), because `encode()` holds `sessionLock` across
    /// `VTCompressionSessionEncodeFrame` and VideoToolbox can invoke
    /// `encodingOutputCallback` synchronously or block submission waiting on
    /// an active callback thread.
    func isCurrentSessionEpoch(_ epoch: UInt64) -> Bool {
        epoch != 0 && activeSessionEpoch.withLock { $0 == epoch }
    }

    /// Delivers a finished encoded frame only when `sessionEpoch` still
    /// matches the live session. Exposed internally so unit tests can prove
    /// stale-epoch deliveries are suppressed after a rebuild or suspend.
    @discardableResult
    func deliverEncodedFrameIfCurrent(
        epoch sessionEpoch: UInt64,
        data: Data,
        timestamp: UInt64,
        isKeyframe: Bool,
        transportGeneration: UInt64
    ) -> Bool {
        deliverEncodedPacketIfCurrent(
            epoch: sessionEpoch,
            packet: EncodedFrameBuffer(storage: data, payloadOffset: 0),
            timestamp: timestamp,
            isKeyframe: isKeyframe,
            transportGeneration: transportGeneration
        )
    }

    @discardableResult
    fileprivate func deliverEncodedPacketIfCurrent(
        epoch sessionEpoch: UInt64,
        packet: EncodedFrameBuffer,
        timestamp: UInt64,
        isKeyframe: Bool,
        transportGeneration: UInt64
    ) -> Bool {
        guard isCurrentSessionEpoch(sessionEpoch) else { return false }
        let sinks = stateLock.withLock { state -> (
            packetSink: ((EncodedFrameBuffer, UInt64, Bool, UInt64) -> Void)?,
            frameSink: ((Data, UInt64, Bool, UInt64) -> Void)?
        ) in
            if wireless {
                state.encodedOutputs &+= 1
            }
            return (state.onEncodedPacket, state.onEncodedFrame)
        }
        if let packetSink = sinks.packetSink {
            // Only extract payload slice if a legacy listener is also attached;
            // in production only `onEncodedPacket` is set, keeping `packet.storage`
            // uniquely referenced for zero-copy in-place wire header writes.
            if let frameSink = sinks.frameSink {
                let rawPayload = packet.payload
                packetSink(packet, timestamp, isKeyframe, transportGeneration)
                frameSink(rawPayload, timestamp, isKeyframe, transportGeneration)
            } else {
                packetSink(packet, timestamp, isKeyframe, transportGeneration)
            }
        } else if let frameSink = sinks.frameSink {
            frameSink(packet.payload, timestamp, isKeyframe, transportGeneration)
        }
        return true
    }

    /// Result of applying average-bitrate and peak-cap properties in place.
    enum InPlaceRateUpdateResult: Equatable {
        case averageRateFailed(OSStatus)
        case applied(targetMbps: Int, peakMbps: Int, limitStatus: OSStatus)
    }

    /// Applies `AverageBitRate` and `DataRateLimits` to a live session. When
    /// `DataRateLimits` fails, `currentPeakMbps` is preserved so later
    /// `updateSettings` calls do not falsely treat the rejected cap as active.
    static func applyInPlaceRateUpdate(
        currentPeakMbps: Int,
        requestedTargetMbps: Int,
        requestedPeakMbps: Int,
        setAverageBitRate: (CFNumber) -> OSStatus,
        setDataRateLimits: (CFArray) -> OSStatus
    ) -> InPlaceRateUpdateResult {
        let rateStatus = setAverageBitRate((requestedTargetMbps * 1_000_000) as CFNumber)
        guard rateStatus == noErr else { return .averageRateFailed(rateStatus) }
        let capBytes = requestedPeakMbps * 1_000_000 / 8
        let limitStatus = setDataRateLimits([capBytes, 1] as CFArray)
        let appliedPeakMbps = limitStatus == noErr ? requestedPeakMbps : currentPeakMbps
        return .applied(targetMbps: requestedTargetMbps, peakMbps: appliedPeakMbps, limitStatus: limitStatus)
    }

    private func releaseSubmittedFrame(serial: UInt64) {
        guard let frame = takeSubmittedFrame(serial: serial), frame.hdrLeaseID != 0 else { return }
        HDRConverter.release(leaseID: frame.hdrLeaseID)
    }

    /// Result of one submission attempt. `noSession` means the settings thread
    /// swapped the session out and the frame never reached VideoToolbox, so no
    /// output callback will run.
    private enum EncodeOutcome {
        case submitted(OSStatus, serial: UInt64, hdrSignalled: Bool)
        case noSession
    }

    func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        transportGeneration: UInt64 = WirelessTransportPressure.currentGeneration,
        hdrLeaseID: UInt64? = nil
    ) {
        // A pooled HDR buffer must not go back into the pool until VideoToolbox
        // is done reading it. The lease rides along as sourceFrameRefcon and is
        // released by the output callback; a skipped or failed encode has no
        // callback, so it releases here. Callers that already hold the lease
        // from `HDRConverter.convertWithLease` pass it directly; the lookup is
        // only a fallback for callers that only have the buffer.
        let leaseID = hdrLeaseID ?? (hdrEnabled ? HDRConverter.leaseID(for: pixelBuffer) : nil)

        // One lock snapshot for the three facts every encode needs up front.
        // Order is load-bearing and preserved from the separate acquisitions:
        // the call counter increments first (wireless cadence logging), then
        // the force-keyframe request is consumed — recovery/startup keyframes
        // must cut through congestion, so consumption precedes the pressure
        // gate below — then the frame rate is read. Returning the frame rate
        // instead of the whole SessionConfig avoids copying its String on
        // every frame.
        let snapshot = stateLock.withLock { state -> (callNumber: UInt64?, shouldForceKeyframe: Bool, frameRate: Int) in
            var callNumber: UInt64? = nil
            if wireless {
                state.encodeCalls &+= 1
                callNumber = state.encodeCalls
            }
            let shouldForceKeyframe = state.pendingForceKeyframe
            if shouldForceKeyframe {
                state.pendingForceKeyframe = false
            }
            return (callNumber, shouldForceKeyframe, state.config.frameRate)
        }
        let callNumber = snapshot.callNumber
        let shouldForceKeyframe = snapshot.shouldForceKeyframe

        // Routine captures can be skipped safely BEFORE VideoToolbox sees
        // them when the wireless sender is backed up; a consumed force
        // request bypasses the gate and is never lost to it.
        if wireless && !shouldForceKeyframe && WirelessTransportPressure.shouldPauseEncoding {
            stateLock.withLock { $0.pressureSkips &+= 1 }
            if let leaseID { HDRConverter.release(leaseID: leaseID) }
            return
        }

        let duration = CMTime(value: 1, timescale: CMTimeScale(clamping: max(1, snapshot.frameRate)))
        let frameProperties: CFDictionary? = shouldForceKeyframe ? Self.forceKeyframeProperties : nil
        let frameIsTenBit = Self.isTenBitBuffer(pixelBuffer)

        // The lock spans the submission so a concurrent swap cannot invalidate
        // the session between this read and the call. The image is wrapped so
        // the closure stays Sendable: the lock, not the wrapper, is what orders
        // the submit against a concurrent teardown.
        let image = SendableImageBuffer(pixelBuffer)
        let inserted = submittedFrames.withLock {
            $0.insert(generation: transportGeneration, leaseID: leaseID)
        }
        if inserted.displacedLeaseID != 0 {
            HDRConverter.release(leaseID: inserted.displacedLeaseID)
        }
        let outcome = sessionLock.withLock { handle -> EncodeOutcome in
            guard let handle else { return .noSession }
            // Stamp the session epoch under the same lock that submits, so a
            // concurrent swap+drain can tell this frame's session apart from
            // the replacement's.
            submittedFrames.withLock { $0.stamp(serial: inserted.serial, epoch: handle.epoch) }
            // Measures the *submit* call, not the encode itself: the hardware
            // media engine does the work asynchronously and reports through the
            // output callback below. The gap between this interval and
            // vtOutputCallback is the encoder's actual latency.
            let encodeSignpost = FramePipelineSignpost.beginInterval(FramePipelineSignpost.vtEncodeSubmit, "submit")
            defer { FramePipelineSignpost.endInterval(FramePipelineSignpost.vtEncodeSubmit, "submit", encodeSignpost) }
            let status = VTCompressionSessionEncodeFrame(
                handle.session,
                imageBuffer: image.value,
                presentationTimeStamp: presentationTimeStamp,
                duration: duration,
                frameProperties: frameProperties,
                sourceFrameRefcon: submittedFrameRefcon(inserted.serial),
                infoFlagsOut: nil
            )
            return .submitted(status, serial: inserted.serial, hdrSignalled: handle.hdrSignalled)
        }

        let hdrSignalled: Bool
        switch outcome {
        case .noSession:
            hdrSignalled = false
            // A session swap must not consume a pending keyframe request.
            if shouldForceKeyframe {
                stateLock.withLock { state in state.pendingForceKeyframe = true }
            }
            releaseSubmittedFrame(serial: inserted.serial)
        case let .submitted(status, serial, signalled) where status != noErr:
            hdrSignalled = signalled
            // The forced IDR that was supposed to ride this frame is still owed:
            // a non-monotonic PTS, a session invalidated mid-flight or
            // kVTVideoEncoderMalfunctionErr all drop the request, and the client
            // then shows frozen/black video until the next natural GOP. Restore
            // and count under one lock acquisition.
            let errorCount = stateLock.withLock { state -> UInt64 in
                if shouldForceKeyframe {
                    state.pendingForceKeyframe = true
                }
                state.encodeErrors &+= 1
                return state.encodeErrors
            }
            // VideoToolbox does not invoke the output callback when submission
            // returns an error, so this path owns the lease. Taking the slot
            // also keeps a late callback from releasing it a second time.
            releaseSubmittedFrame(serial: serial)
            // Logged for USB too: a silently dropped encode is indistinguishable
            // from a stalled display on either transport.
            if errorCount <= 3 || errorCount.isMultiple(of: 60) {
                debugLog("VideoToolbox encode rejected frame (\(wireless ? "wireless" : "usb")): status=\(status), errors=\(errorCount)")
            }
        case let .submitted(_, _, signalled):
            hdrSignalled = signalled
        }

        if hdrSignalled != frameIsTenBit {
            noteColorimetryMismatch(frameIsTenBit: frameIsTenBit, signalled: hdrSignalled)
        }

        if wireless, let callNumber = callNumber, callNumber.isMultiple(of: 60) {
            let stats = stateLock.withLock { state in
                (state.encodeCalls, state.encodedOutputs, state.encodeErrors, state.pressureSkips, state.colorimetryMismatches)
            }
            let pressure = WirelessTransportPressure.diagnosticSnapshot()
            debugLog(
                "Encoder cadence: calls=\(stats.0), outputs=\(stats.1), " +
                "errors=\(stats.2), pressureSkips=\(stats.3), " +
                "colorimetryMismatches=\(stats.4), " +
                "pressureInFlight=\(pressure.sendsInFlight), " +
                "pressureBytes=\(pressure.bytesInFlight), " +
                "tcpAvailable=\(pressure.availableSendBuffer.map(String.init) ?? "unknown")"
            )
        }
    }

    func noteEncodedOutput() {
        guard wireless else { return }
        stateLock.withLock { $0.encodedOutputs &+= 1 }
    }

    func noteAsyncEncodeError(status: OSStatus) {
        let errorCount = stateLock.withLock { state -> UInt64 in
            state.encodeErrors &+= 1
            return state.encodeErrors
        }
        if errorCount <= 3 || errorCount.isMultiple(of: 60) {
            debugLog("VideoToolbox async encode failed (\(wireless ? "wireless" : "usb")): status=\(status), errors=\(errorCount)")
        }
    }

    private static func isTenBitBuffer(_ buffer: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        return format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    }

    /// A frame whose bit depth does not match the session's VUI means the
    /// receiver is applying a transfer function the pixels were not encoded
    /// with (PQ on 8-bit SDR, or the reverse). It cannot be fixed per frame —
    /// the VUI lives in the bitstream header — so it is surfaced loudly.
    private func noteColorimetryMismatch(frameIsTenBit: Bool, signalled: Bool) {
        let count = stateLock.withLock { state -> UInt64 in
            state.colorimetryMismatches &+= 1
            return state.colorimetryMismatches
        }
        if count <= 3 || count.isMultiple(of: 60) {
            debugLog("Colorimetry mismatch #\(count): session VUI says \(signalled ? "10-bit PQ" : "8-bit SDR") but the frame is \(frameIsTenBit ? "10-bit" : "8-bit")")
        }
    }

    deinit {
        // No CompleteFrames here: it emits every pending frame's output
        // callback synchronously, which resurrects a half-taken-down object
        // through the unretained refcon and fires after capture has stopped
        // accepting frames. Invalidate drops the pending frames instead.
        let outgoing = sessionLock.withLock { current -> SessionHandle? in
            let outgoing = current
            current = nil
            activeSessionEpoch.withLock { $0 = 0 }
            return outgoing
        }
        if let session = outgoing?.session {
            VTCompressionSessionInvalidate(session)
        }
        for leaseID in submittedFrames.withLock({ $0.drainLeaseIDs() }) {
            HDRConverter.release(leaseID: leaseID)
        }
    }

    // MARK: - Session configuration

    /// Test seam: the next `makeConfiguredSession()` fails when set, so the
    /// "a rebuild could not be built" path is testable on machines where a
    /// real allocation failure cannot be provoked. False in normal use.
    /// Consume-once: each call that observes it clears it, so a test can fail
    /// exactly one rebuild and watch the next one succeed.
    static var failNextSessionCreation = false

    /// Test-only observability: whether a compression session is currently
    /// published. A read-only view of existing state — nothing in the app
    /// depends on it.
    var hasLiveSession: Bool { sessionLock.withLock { $0 != nil } }

    /// Epoch of the published session (nil while suspended or sessionless).
    /// An in-place rate update keeps the epoch; a rebuild increments it, so
    /// tests can prove which path `updateSettings` took. Internal for
    /// `@testable` access; nothing in the app depends on it.
    var liveSessionEpoch: UInt64? {
        let epoch = activeSessionEpoch.withLock { $0 }
        return epoch == 0 ? nil : epoch
    }

    /// Resolved rate control of the published session, for the same test
    /// observability as `liveSessionEpoch`.
    var liveRateControlForTesting: (targetMbps: Int, peakMbps: Int)? {
        sessionLock.withLock { handle in handle.map { (targetMbps: $0.targetMbps, peakMbps: $0.peakMbps) } }
    }

    /// Whether `suspend()` currently holds the encoder sessionless.
    var isSuspendedForTesting: Bool { stateLock.withLock { $0.suspended } }

    /// Everything `makeConfiguredSession` programs into a session, resolved
    /// without touching VideoToolbox. `updateSettings` resolves this first
    /// and compares it against the published handle's cache to pick the
    /// no-op / in-place / rebuild path.
    private struct SessionBuildParams {
        let resolution: EncoderRateControlPolicy.Resolution
        let presetMbps: Int
        let hdrRequested: Bool
        let hdrSignalled: Bool
        let sdrPrimaries: EncodedColorProfile.Primaries
        let profile: CFString
        let gopFrames: Int
        let keyFrameIntervalDurationSeconds: Double
        let adaptiveUSBEnabled: Bool
        let allowFrameReordering: Bool
    }

    private func buildParams(for config: SessionConfig) -> SessionBuildParams {
        let presetMbps: Int
        switch config.quality {
        case "ultralow": presetMbps = 6
        case "low": presetMbps = 12
        case "medium": presetMbps = 20
        case "high": presetMbps = 30
        // EXP-FORK ultra ladder, now bitrate-bounded
        case "extrahigh": presetMbps = 40
        case "max": presetMbps = 50
        case "ultra": presetMbps = 60
        default: presetMbps = 20
        }

        let expBitrate = UserDefaults.standard.object(forKey: "SideScreen_exp_bitrate") as? Int
        let isWireless = wireless
        let resolution = EncoderRateControlPolicy.resolve(
            EncoderRateControlPolicy.Request(
                qualityPresetMbps: presetMbps,
                uiBitrateMbps: config.bitrateMbps,
                gamingBoost: config.gamingBoost,
                isWireless: isWireless,
                experimentalBitrateMbps: expBitrate,
                sessionCapMbps: isWireless
                    ? WirelessFreshnessPolicy.averageBitrateMbps
                    : maxBitrateMbps
            )
        )

        let hdrRequested = HDRConverter.isTenBitPQActive(width: width, height: height)
        // VideoToolbox exposes no 10-bit H.264 profile constant, so an AVC
        // session cannot carry the PQ VUI: declaring it would label 8-bit
        // frames as HDR. H.264 therefore stays 8-bit SDR.
        let hdrSignalled = hdrRequested && codec == .hevc

        // EXP-FORK knobs (SideScreen_exp_*; absent = current production behavior):
        //   SideScreen_exp_profile  "main10" -> HEVC Main10 (10-bit) profile
        let expProfile = UserDefaults.standard.string(forKey: "SideScreen_exp_profile")
        let profile: CFString
        if codec == .hevc {
            // HDR mode forces Main10 (10-bit HEVC) — the tablet needs it for the
            // HDR path regardless of the profile knob.
            profile = (hdrSignalled || expProfile == "main10") ? kVTProfileLevel_HEVC_Main10_AutoLevel
                : (expProfile == "main42210" ? kVTProfileLevel_HEVC_Main42210_AutoLevel
                    : kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            // Constrained Baseline (symbol 0x42), not Main (0x4D): the Android 8/9
            // Baseline-only AVC decoders still in the field reject Main outright,
            // and screen content gains nothing from it. The cost is CAVLC
            // entropy coding instead of CABAC — roughly 10-15% more bytes for
            // the same quality at a bitrate target that is deliberately bounded
            // anyway.
            profile = kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
        }

        // SideScreen_exp_gop still overrides the frame-count interval.
        let expGop = UserDefaults.standard.object(forKey: "SideScreen_exp_gop") as? Int
        let adaptiveUSBEnabled = !isWireless && USBAdaptiveFramePacer.isEnabled(maxFPS: config.frameRate)
        let safetyGopSeconds = EncoderGOPPolicy.safetySeconds(
            isWireless: isWireless,
            frameRate: config.frameRate,
            adaptiveUSBEnabled: adaptiveUSBEnabled
        )
        let defaultGopFrames = config.frameRate * safetyGopSeconds
        let gopFrames = max(1, expGop ?? defaultGopFrames)
        // The duration limit is floored by EncoderGOPPolicy so sparse frames
        // (1 FPS keepalives) cannot turn it into a periodic IDR storm; the
        // frame-count GOP stays the binding periodic limit at real rates.
        let keyFrameIntervalDurationSeconds = EncoderGOPPolicy.keyFrameIntervalDurationSeconds(
            gopFrames: gopFrames,
            frameRate: config.frameRate
        )

        // SideScreen_exp_bframes: allow B-frames (default false)
        let allowFrameReordering = UserDefaults.standard.object(forKey: "SideScreen_exp_bframes") as? Bool ?? false
        let sdrPrimaries = EncodedColorProfile.capturePrimaries

        return SessionBuildParams(
            resolution: resolution,
            presetMbps: presetMbps,
            hdrRequested: hdrRequested,
            hdrSignalled: hdrSignalled,
            sdrPrimaries: sdrPrimaries,
            profile: profile,
            gopFrames: gopFrames,
            keyFrameIntervalDurationSeconds: keyFrameIntervalDurationSeconds,
            adaptiveUSBEnabled: adaptiveUSBEnabled,
            allowFrameReordering: allowFrameReordering
        )
    }

    /// Builds a fully configured session without publishing it, so a rebuild can
    /// swap atomically and tear the old session down afterwards.
    private func makeConfiguredSession(for config: SessionConfig, params resolvedParams: SessionBuildParams? = nil) -> SessionHandle? {
        if Self.failNextSessionCreation {
            Self.failNextSessionCreation = false
            debugLog("Injected VideoToolbox session creation failure (test seam)")
            return nil
        }
        let params = resolvedParams ?? buildParams(for: config)
        var session: VTCompressionSession?

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: encodingOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )

        guard status == noErr, let session else {
            debugLog("Failed to create compression session: \(status)")
            return nil
        }

        // Ultra-low latency config for real-time streaming
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        if #available(macOS 14.0, *) {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                value: kCFBooleanTrue
            )
        }

        if params.hdrRequested && codec != .hevc {
            debugLog("HDR mode with H.264: 10-bit PQ cannot be signalled over AVC (no Main10 profile constant) — encoding BT.709")
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: params.profile)

        // CUT (audit Entry S, 2026-08-16 follow-up): Quality-based rate control
        // is unbounded on this path — with kVTCompressionPropertyKey_Quality
        // set, VideoToolbox ignores AverageBitRate AND DataRateLimits
        // (receipts: byte-identical output at 10 vs 60 Mbps; 73.6 Mbps
        // measured against 30/45 limits). Motion bursts then overloaded the
        // transport/tablet decoder (the 34-39fps collapse + drop cascades).
        // Production now uses bitrate-based VBR: AverageBitRate as the soft
        // target, DataRateLimits as the 1-second hard cap at 1.5x.
        let rateControl = params.resolution
        let targetMbps = rateControl.targetMbps
        let avgBps = targetMbps * 1_000_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: avgBps as CFNumber)

        // Hard cap: bytes over a 1s window at 1.5x target. Target and peak
        // ceiling are resolved together by EncoderRateControlPolicy.
        let peakMbps = rateControl.peakMbps
        let capBytes = peakMbps * 1_000_000 / 8
        let dataRateLimits = [capBytes, 1] as CFArray
        let limitStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits)
        debugLog(
            "Rate control: path=\(wireless ? "wireless" : "usb") avg=\(targetMbps)Mbps cap=\(peakMbps)Mbps/1s " +
            "source=\(rateControl.source.rawValue) ui=\(config.bitrateMbps)Mbps preset=\(params.presetMbps)Mbps " +
            (rateControl.clampedInput ? "clamped=true " : "") +
            "(DataRateLimits status=\(limitStatus))"
        )

        // Frame rate settings
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: config.frameRate as CFNumber)

        // TCP preserves reference frames, reconnect/startup forces an IDR, and
        // Android explicitly requests one when its decoder is reset or loses
        // input, so the periodic safety GOP only needs to bound how long a
        // stream can go without a scheduled sync frame. The frame-count
        // limit comes from EncoderGOPPolicy (30s safety floor);
        // the duration limit is floored well above that period so sparse
        // frames — a 1-FPS clean-screen keepalive, low-rate adaptive USB —
        // are spaced by frame count, never turned into periodic IDR bursts
        // by a short duration limit firing on every keepalive.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: params.gopFrames as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: params.keyFrameIntervalDurationSeconds as CFNumber)
        debugLog("Safety GOP: \(params.gopFrames) frames / \(String(format: "%.1f", params.keyFrameIntervalDurationSeconds))s duration floor (adaptiveUSB=\(params.adaptiveUSBEnabled))")

        // Critical for low latency - NO frame reordering (no B-frames)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: (params.allowFrameReordering ? kCFBooleanTrue : kCFBooleanFalse))

        // ALWAYS zero frame delay for real-time streaming (not just gaming boost)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)

        // Rate control note: kVTCompressionPropertyKey_Quality is deliberately
        // NEVER set here — it overrides bitrate-based control entirely (see
        // the rate-control block above for the receipts). Preset names map to
        // bitrate targets; gamingBoost pins quality="ultralow" in the
        // constructor, i.e. a fast 6/9 Mbps bounded profile.

        // EXP-FORK: HDR signalling (SideScreen_exp_hdr=1) — write the VUI
        // colorimetry via SESSION properties (pixel-buffer attachments are
        // ignored by VT — verified 2026-08-15). Only written when a 10-bit PQ
        // buffer is genuinely what gets encoded; the SDR path signals only when
        // the captured primaries are not BT.709. Content must match:
        // 10-bit buffers, PQ-encoded, BT.2020. NOTE: HLG transfer breaks the HW
        // encoder (-12902 at encode); PQ is the working combination.
        if params.hdrSignalled {
            EncodedColorProfile.apply(to: session, hdr: true, sdrPrimaries: params.sdrPrimaries, codec: codec)
        } else {
            EncodedColorProfile.apply(to: session, hdr: false, sdrPrimaries: params.sdrPrimaries, codec: codec)
        }

        VTCompressionSessionPrepareToEncodeFrames(session)

        let mode = config.gamingBoost ? "🎮 GAMING BOOST" : config.quality.uppercased()
        let codecName = codec == .hevc ? "H.265" : "H.264"
        debugLog("VideoToolbox encoder configured (" + codecName + ", quality=" + mode + ", " + String(config.frameRate) + "fps)")
        let epoch = nextSessionEpoch.withLock { counter -> UInt64 in
            counter &+= 1
            return counter
        }
        return SessionHandle(
            session: session,
            hdrSignalled: params.hdrSignalled,
            sdrPrimaries: params.sdrPrimaries,
            targetMbps: targetMbps,
            peakMbps: peakMbps,
            codec: codec,
            width: width,
            height: height,
            frameRate: config.frameRate,
            profile: params.profile,
            gopFrames: params.gopFrames,
            keyFrameIntervalDurationSeconds: params.keyFrameIntervalDurationSeconds,
            allowFrameReordering: params.allowFrameReordering,
            epoch: epoch
        )
    }
}

// Static start code to avoid repeated allocations
private let nalStartCode: [UInt8] = [0, 0, 0, 1]
private let plausibleFrameAgeNs: UInt64 = 60_000_000_000
/// A parameter-set count larger than this is a corrupt format description, not
/// a real VPS/SPS/PPS set.
private let maxParameterSetCount = 16

/// CVPixelBuffer is a CF type the compiler refuses to treat as Sendable. This
/// wrapper only exists so the submit can run inside the session lock.
private struct SendableImageBuffer: @unchecked Sendable {
    let value: CVPixelBuffer

    init(_ value: CVPixelBuffer) {
        self.value = value
    }
}

/// The submitted-frame serial rides through `sourceFrameRefcon` as a plain
/// integer so the per-frame path stays allocation-free. The generation and
/// HDR lease for that serial live in the encoder's fixed table. Serials start
/// at 1, so a null refcon always means "no tracked frame".
private func submittedFrameRefcon(_ serial: UInt64) -> UnsafeMutableRawPointer? {
    guard serial != 0 else { return nil }
    return UnsafeMutableRawPointer(bitPattern: Int(bitPattern: UInt(truncatingIfNeeded: serial)))
}

private func submittedFrameSerial(from refcon: UnsafeMutableRawPointer) -> UInt64 {
    UInt64(UInt(bitPattern: UnsafeRawPointer(refcon)))
}

/// VideoToolbox preserves the submitted presentation timestamp on the encoded
/// sample. Most SideScreen capture paths use the host-time clock; when they do,
/// reuse that PTS for frame-age profiling instead of heap-allocating an 8-byte
/// sourceFrameRefcon on every frame. If a source uses another timebase,
/// fail closed to current uptime so transport metadata remains well formed.
///
/// The plausible-PTS path and the fail-closed path are different clocks'
/// opinions about the same frame, so the raw result can step backwards from one
/// frame to the next. The receiver clocks this stream against a single
/// monotonic reference, so a backwards step would make every derived
/// capture-to-arrival age wrong. Clamp to the last value emitted.
private let lastEmittedFrameTimestamp = OSAllocatedUnfairLock(initialState: UInt64(0))

private func frameTimestampNanoseconds(_ sampleBuffer: CMSampleBuffer, nowNs now: UInt64) -> UInt64 {
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    guard pts.isNumeric else { return monotonicFrameTimestamp(now) }

    let seconds = pts.seconds
    guard seconds.isFinite, seconds >= 0 else { return monotonicFrameTimestamp(now) }
    let ptsNsDouble = seconds * 1_000_000_000.0
    guard ptsNsDouble <= Double(now) else { return monotonicFrameTimestamp(now) }

    let ptsNs = UInt64(ptsNsDouble.rounded())
    guard now - ptsNs <= plausibleFrameAgeNs else { return monotonicFrameTimestamp(now) }
    return monotonicFrameTimestamp(ptsNs)
}

private func monotonicFrameTimestamp(_ candidate: UInt64) -> UInt64 {
    lastEmittedFrameTimestamp.withLock { last in
        let value = max(candidate, last)
        last = value
        return value
    }
}

private let encodingOutputCallback: VTCompressionOutputCallback = { (outputCallbackRefCon, sourceFrameRefcon, status, _, sampleBuffer) in
    guard let refcon = outputCallbackRefCon else { return }
    let encoder = Unmanaged<VideoEncoder>.fromOpaque(refcon).takeUnretainedValue()

    // The HDR lease rides in the submitted-frame slot: VideoToolbox is done
    // with the pixel buffer, so the converter can hand it to the next frame.
    // Released on every exit path because a leaked lease would cost the pool
    // a buffer until it is reclaimed. The generation captured at submit time
    // is what the USB load controller must see — the generation that is
    // current when this callback runs may already belong to the next session.
    let submitted: (transportGeneration: UInt64, hdrLeaseID: UInt64, sessionEpoch: UInt64)?
    if let sourceFrameRefcon {
        submitted = encoder.takeSubmittedFrame(serial: submittedFrameSerial(from: sourceFrameRefcon))
    } else {
        submitted = nil
    }
    if let leaseID = submitted?.hdrLeaseID, leaseID != 0 {
        HDRConverter.release(leaseID: leaseID)
    }

    // Fence stale callbacks from an invalidated/suspended session (including
    // already-drained slots) before counting async errors or doing Annex-B
    // byte work. Uses the leaf `activeSessionEpoch` lock — never `sessionLock`.
    guard let submitted, encoder.isCurrentSessionEpoch(submitted.sessionEpoch) else {
        return
    }

    guard status == noErr else {
        encoder.noteAsyncEncodeError(status: status)
        return
    }
    guard let sampleBuffer = sampleBuffer else {
        return
    }

    // The one stage in the whole pipeline with real managed byte work: this
    // copies the already-compressed bitstream into the buffer that goes on the
    // wire. Everything else on the host either hands off to a platform API or
    // is already SIMD, so this is where any Swift-vs-C/Rust difference would
    // actually show up if it exists at all.
    // VideoToolbox may deliver output callbacks concurrently, so this
    // interval needs a unique ID rather than the exclusive default.
    let annexSignpost = FramePipelineSignpost.beginInterval(FramePipelineSignpost.vtOutputCallback, "annexb", uniqueID: true)
    defer { FramePipelineSignpost.endInterval(FramePipelineSignpost.vtOutputCallback, "annexb", annexSignpost) }

    let encodeCompletedNs = DispatchTime.now().uptimeNanoseconds
    let timestamp = frameTimestampNanoseconds(sampleBuffer, nowNs: encodeCompletedNs)
    if encoder.mayUseUSBAdaptiveLoad, encodeCompletedNs >= timestamp {
        USBAdaptiveLoadController.shared.observeEncodedFrameAge(
            generation: submitted.transportGeneration,
            ageNs: encodeCompletedNs - timestamp,
            nowNs: encodeCompletedNs
        )
    }

    // Extract encoded data
    guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

    var lengthAtOffset: Int = 0
    var totalLength: Int = 0
    var dataPointer: UnsafeMutablePointer<Int8>?

    let statusCode = CMBlockBufferGetDataPointer(
        dataBuffer,
        atOffset: 0,
        lengthAtOffsetOut: &lengthAtOffset,
        totalLengthOut: &totalLength,
        dataPointerOut: &dataPointer
    )

    guard statusCode == kCMBlockBufferNoErr,
          totalLength > 0,
          let dataPointer = dataPointer else {
        return
    }

    // CF-level attachment read: no per-frame dictionary bridging (see
    // isSyncSample(sampleBuffer:) for the exact semantics).
    let isKeyframe = VideoEncoder.isSyncSample(sampleBuffer: sampleBuffer)

    // Pre-allocate estimated size including optional wire-header headroom so
    // StreamingServer can write the 5/14-byte header in place and issue one
    // contiguous NWConnection.send without a second allocation or batching.
    let headroom = encoder.prefersPacketHeadroom ? EncodedFrameBuffer.wireHeaderHeadroom : 0
    let estimatedSize = headroom + totalLength + (isKeyframe ? 256 : 0) + 32
    var frameData = Data(capacity: estimatedSize)
    if headroom > 0 {
        frameData.count = headroom
    }

    if isKeyframe {
        appendParameterSets(for: sampleBuffer, codec: encoder.codec, into: &frameData)
    }

    if lengthAtOffset >= totalLength {
        // Contiguous: one copy of the AVCC payload into the wire buffer,
        // then the length prefixes are patched to start codes in place.
        VideoEncoder.appendAnnexBFrameCopyPatch(
            from: UnsafeRawPointer(dataPointer),
            totalLength: totalLength,
            into: &frameData
        )
    } else {
        // Non-contiguous CMBlockBuffer: copy straight into the wire buffer's
        // tail with CMBlockBufferCopyDataBytes — no intermediate contiguous
        // buffer and no second full-frame copy before patching.
        guard VideoEncoder.appendAnnexBFrameCopy(
            from: dataBuffer,
            totalLength: totalLength,
            into: &frameData
        ) else { return }
    }

    encoder.deliverEncodedPacketIfCurrent(
        epoch: submitted.sessionEpoch,
        packet: EncodedFrameBuffer(storage: frameData, payloadOffset: headroom),
        timestamp: timestamp,
        isKeyframe: isKeyframe,
        transportGeneration: submitted.transportGeneration
    )
}

extension VideoEncoder {
    /// CoreMedia's contract (CMSampleBuffer.h): "absence of this key implies
    /// Sync". VideoToolbox relies on it — its IDRs carry no NotSync key at all
    /// (`[DependsOnOthers: 0]`), and only dependent frames carry NotSync=true.
    /// Demanding an explicit NotSync=false therefore classified every real
    /// keyframe as a P-frame, and StreamingServer's wait-for-sync gate dropped
    /// the entire stream. Only a present key with a non-Boolean value is
    /// treated as "not sync", since that is malformed rather than absent.
    static func isSyncSample(attachments: [[CFString: Any]]?) -> Bool {
        guard let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] else { return true }
        return (notSync as? Bool) == false
    }

    /// First attachment dictionary of a sample, read at the CF level. This is
    /// the per-frame hot path: the previous implementation bridged the whole
    /// attachments array to `[[CFString: Any]]` dictionaries on every frame.
    static func firstAttachmentDictionary(in sampleBuffer: CMSampleBuffer) -> CFDictionary? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let firstRaw = CFArrayGetValueAtIndex(attachments, 0) else {
            return nil
        }
        // CFArrayGetValueAtIndex returns an unretained raw pointer; the type
        // ID check is what makes the bitCast to CFDictionary sound.
        let first = Unmanaged<AnyObject>.fromOpaque(firstRaw).takeUnretainedValue()
        guard CFGetTypeID(first) == CFDictionaryGetTypeID() else { return nil }
        return unsafeBitCast(first, to: CFDictionary.self)
    }

    /// Sync decision for one sample buffer, with the exact semantics of
    /// `isSyncSample(attachments:)`: an absent NotSync key (or no attachment
    /// dictionary at all) means sync — CoreMedia's contract, and how
    /// VideoToolbox marks IDRs. A present non-Boolean value is malformed and
    /// means not-sync. No Swift/ObjC dictionary bridging: the value's type ID
    /// is checked directly, so a CFNumber 0 is malformed here exactly as the
    /// bridged version treated a non-Bool.
    static func isSyncSample(sampleBuffer: CMSampleBuffer) -> Bool {
        isSyncSample(attachmentDictionary: firstAttachmentDictionary(in: sampleBuffer))
    }

    static func isSyncSample(attachmentDictionary dictionary: CFDictionary?) -> Bool {
        guard let dictionary else { return true }
        // CFDictionaryGetValue takes the key as a raw pointer; the constant
        // itself is never owned or freed here, only borrowed for the lookup.
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        guard let valueRaw = CFDictionaryGetValue(dictionary, key) else { return true }
        let value = Unmanaged<AnyObject>.fromOpaque(valueRaw).takeUnretainedValue()
        guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self)) == false
    }

    /// Contiguous Annex-B conversion with a single payload copy: the AVCC
    /// bytes are appended verbatim after whatever header the caller already
    /// wrote (parameter sets), and each 4-byte length prefix is then patched
    /// in place to a start code. Byte-for-byte identical to walking with
    /// `appendAnnexBFrame`, including truncation on a corrupt length word.
    static func appendAnnexBFrameCopyPatch(from pointer: UnsafeRawPointer, totalLength: Int, into frameData: inout Data) {
        let payloadStart = frameData.count
        frameData.append(pointer.assumingMemoryBound(to: UInt8.self), count: totalLength)
        patchAnnexBPrefixes(in: &frameData, payloadStart: payloadStart, payloadLength: totalLength)
    }

    /// Non-contiguous Annex-B conversion: `CMBlockBufferCopyDataBytes` writes
    /// the payload directly into `frameData`'s tail (after any parameter-set
    /// header), then prefixes are patched in place. Returns false — with
    /// `frameData` restored to its entry state — when the copy fails, in
    /// which case the caller must drop the frame, matching the previous
    /// intermediate-buffer path.
    static func appendAnnexBFrameCopy(from blockBuffer: CMBlockBuffer, totalLength: Int, into frameData: inout Data) -> Bool {
        let payloadStart = frameData.count
        frameData.count = payloadStart + totalLength
        let copyStatus = frameData.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: base.advanced(by: payloadStart)
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            frameData.count = payloadStart
            return false
        }
        patchAnnexBPrefixes(in: &frameData, payloadStart: payloadStart, payloadLength: totalLength)
        return true
    }

    /// Walks the length-prefixed payload already copied into `frameData` and
    /// rewrites each 4-byte length prefix to `00 00 00 01` in place. The
    /// bounds checks and truncation logging are verbatim from
    /// `appendAnnexBFrame`: on a violation the payload is truncated at the
    /// offending length word, keeping every NAL completed before it.
    private static func patchAnnexBPrefixes(in frameData: inout Data, payloadStart: Int, payloadLength: Int) {
        var truncateAt: Int?
        frameData.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else {
                truncateAt = payloadStart
                return
            }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            while offset < payloadLength {
                guard payloadLength - offset >= 4 else {
                    debugLog("Annex-B walk: \(payloadLength - offset) trailing byte(s) with no length prefix — truncating frame")
                    truncateAt = payloadStart + offset
                    break
                }
                var nalLength: UInt32 = 0
                memcpy(&nalLength, bytes.advanced(by: payloadStart + offset), 4)
                nalLength = UInt32(bigEndian: nalLength)
                guard Int(nalLength) <= payloadLength - offset - 4 else {
                    debugLog("Annex-B walk: NAL length \(nalLength) exceeds \(payloadLength - offset - 4) remaining byte(s) — truncating frame")
                    truncateAt = payloadStart + offset
                    break
                }
                let prefix = bytes.advanced(by: payloadStart + offset)
                prefix[0] = 0
                prefix[1] = 0
                prefix[2] = 0
                prefix[3] = 1
                offset += 4 + Int(nalLength)
            }
        }
        if let truncateAt {
            frameData.removeSubrange(truncateAt..<frameData.count)
        }
    }

    /// Converts length-prefixed NAL units to Annex-B (4-byte start codes) and
    /// appends them. Both loop invariants are load-bearing: without them a
    /// corrupt length word is an out-of-bounds read of up to 4 GiB appended
    /// straight into the bytes that go on the wire. A violation truncates the
    /// frame instead of crashing — a damaged frame is recoverable, a dead
    /// sender is not.
    static func appendAnnexBFrame(from pointer: UnsafeRawPointer, totalLength: Int, into frameData: inout Data) {
        var offset = 0
        while offset < totalLength {
            guard totalLength - offset >= 4 else {
                debugLog("Annex-B walk: \(totalLength - offset) trailing byte(s) with no length prefix — truncating frame")
                break
            }
            var nalLength: UInt32 = 0
            memcpy(&nalLength, pointer.advanced(by: offset), 4)
            nalLength = UInt32(bigEndian: nalLength)
            offset += 4
            guard Int(nalLength) <= totalLength - offset else {
                debugLog("Annex-B walk: NAL length \(nalLength) exceeds \(totalLength - offset) remaining byte(s) — truncating frame")
                break
            }
            frameData.append(contentsOf: nalStartCode)
            frameData.append(pointer.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: Int(nalLength))
            offset += Int(nalLength)
        }
    }
}

/// Prepends VPS/SPS/PPS for HEVC, SPS/PPS for H.264. Every fetch is status
/// checked: an unchecked pointer/size pair from a bad format description is an
/// arbitrary read.
private func appendParameterSets(for sampleBuffer: CMSampleBuffer, codec: StreamCodec, into frameData: inout Data) {
    guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

    var parameterSetCount: Int = 0
    let countStatus: OSStatus
    if codec == .hevc {
        countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDescription, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: nil)
    } else {
        countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: nil)
    }
    guard countStatus == noErr else {
        debugLog("Parameter set count query failed: \(countStatus) — keyframe sent without SPS/PPS")
        return
    }
    guard parameterSetCount > 0, parameterSetCount <= maxParameterSetCount else {
        debugLog("Implausible parameter set count \(parameterSetCount) — keyframe sent without SPS/PPS")
        return
    }

    for i in 0..<parameterSetCount {
        var parameterSetPointer: UnsafePointer<UInt8>?
        var parameterSetSize: Int = 0
        let status: OSStatus
        if codec == .hevc {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDescription, parameterSetIndex: i, parameterSetPointerOut: &parameterSetPointer, parameterSetSizeOut: &parameterSetSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        } else {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription, parameterSetIndex: i, parameterSetPointerOut: &parameterSetPointer, parameterSetSizeOut: &parameterSetSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        }
        guard status == noErr, let pointer = parameterSetPointer, parameterSetSize > 0 else {
            debugLog("Parameter set \(i) fetch failed (status \(status)) — stopping at \(i) of \(parameterSetCount)")
            break
        }
        frameData.append(contentsOf: nalStartCode)
        frameData.append(pointer, count: parameterSetSize)
    }
}
