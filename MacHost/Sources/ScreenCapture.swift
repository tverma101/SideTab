import Foundation
import AppKit
@preconcurrency import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreGraphics
import CoreVideo
import IOSurface
import IOKit.pwr_mgt
import os

// MARK: - SCStreamDelegate

/// Holds the CGDisplayStream a fallback handler belongs to without retaining
/// it. The handler is retained by the stream, so a strong reference here would
/// cycle and keep a stopped stream alive.
private final class FallbackStreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stream: CGDisplayStream?

    func store(_ stream: CGDisplayStream) {
        lock.lock()
        self.stream = stream
        lock.unlock()
    }

    func load() -> CGDisplayStream? {
        lock.lock()
        defer { lock.unlock() }
        return stream
    }
}

private class StreamDelegate: NSObject, SCStreamDelegate {
    var onStreamError: ((Error) -> Void)?

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let nsError = error as NSError
        debugLog("SCStream stopped with error — domain: \(nsError.domain), code: \(nsError.code), description: \(nsError.localizedDescription)")
        onStreamError?(error)
    }
}

// MARK: - Continuation plumbing

/// Resumes a checked continuation at most once. Hung work can still finish
/// after its timeout fired, and resuming a continuation a second time traps
/// with SWIFT TASK CONTINUATION MISUSE.
private final class ContinuationOneShot<Value>: @unchecked Sendable {
    private struct State {
        var resumed = false
        var continuation: CheckedContinuation<Value, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ continuation: CheckedContinuation<Value, Error>) {
        state.withLock { $0.continuation = continuation }
    }

    /// Returns true when this call is the one that resumed the continuation.
    @discardableResult
    func finish(_ result: Result<Value, Error>) -> Bool {
        let pending = state.withLock { state -> CheckedContinuation<Value, Error>? in
            guard !state.resumed else { return nil }
            state.resumed = true
            return state.continuation
        }
        guard let pending else { return false }
        pending.resume(with: result)
        return true
    }
}

// MARK: - Encode backpressure

/// Admission control for in-flight encodes. One instance per encode session:
/// a superseded session's still-draining blocks must not be able to push a
/// shared counter below zero, which would disable backpressure for the rest
/// of the session.
struct EncodeBackpressure: @unchecked Sendable {
    private let inFlight = OSAllocatedUnfairLock(initialState: Int32(0))
    private let limit: Int32

    init(limit: Int32 = 2) {
        self.limit = limit
    }

    /// Reserves an encode slot. False means the caller must drop the frame.
    /// A negative count means a drain from another session is still landing,
    /// so the gate fails closed until it catches up.
    func admit() -> Bool {
        inFlight.withLock { counter in
            guard counter >= 0, counter < limit else { return false }
            counter &+= 1
            return true
        }
    }

    /// Returns a slot taken by `admit()`.
    func release() {
        inFlight.withLock { $0 &-= 1 }
    }

    var count: Int32 { inFlight.withLock { $0 } }
}

// MARK: - ScreenCapture

class ScreenCapture {
    private var virtualDisplayID: CGDirectDisplayID?
    private var refreshRate: Int = 60
    private var frameRateCap: Int?
    /// Transport mode is supplied by AppDelegate once per session. Do not
    /// infer it from an optional FPS cap: a future USB cadence cap must never
    /// enable wireless-only capture/pressure behavior.
    private var connectionMode: ConnectionMode = .usb

    // Thread-safe state for cross-thread access (frame output queue + main queue)
    private let stateLock = OSAllocatedUnfairLock(initialState: FrameMonitorState())

    /// Session state touched by the caller thread, the capture queue, the
    /// encode queue, the network queue and main. These have no thread affinity
    /// to rely on, so every read and write goes through this lock — a plain
    /// property would give the generation fence no happens-before edge.
    private enum PauseReason: Hashable {
        case noClient, displaySleep, systemSleep, screenLocked
    }

    private struct SessionState {
        /// Bumped on every stopStreaming and every restart so a superseded
        /// in-flight restart Task aborts instead of resurrecting capture.
        var generation: UInt64 = 0
        /// True between startStreaming and stopStreaming. Guards wake-triggered
        /// restarts from re-enabling capture after a stop.
        var isStreaming = false
        var pauseReasons: Set<PauseReason> = []
        var idlePaused: Bool { !pauseReasons.isEmpty }
        var hostSleeping: Bool {
            pauseReasons.contains(.displaySleep)
                || pauseReasons.contains(.systemSleep)
                || pauseReasons.contains(.screenLocked)
        }
        var idleGeneration: UInt64 = 0
        var encoder: VideoEncoder?
        var codec: StreamCodec = .hevc
        var clientDecodeLimit: (width: Int, height: Int)?
        var encodeQueue: DispatchQueue?
        var stream: SCStream?
        var display: SCDisplay?
        /// Owned by the session rather than by bare properties: setup,
        /// teardown, the fallback path, the frame handler and stopStreaming
        /// all reach these from the capture queue, a restart Task, the
        /// network queue and main. The delegate in particular is also the only
        /// thing that promotes a capture error into recovery, so losing a
        /// reference to it strands the stream silently.
        var streamOutput: StreamOutput?
        var streamDelegate: StreamDelegate?
        var cgDisplayStream: CGDisplayStream?
        /// Geometry/format snapshot of the published stream's configuration,
        /// used to build step-down/restore configurations for
        /// `SCStream.updateConfiguration` without rebuilding the stream.
        var samplingConfiguration: SamplingConfiguration?
        /// The exact CGDisplayStream passed to stop(). Its stopped callback and
        /// the timeout may release only this object. A replacement published
        /// while the callback is still outstanding stays in `cgDisplayStream`.
        var cgDisplayStreamStopping: CGDisplayStream?
        /// True while a restart worker is running an attempt. A request that
        /// arrives while one is in flight still bumps `generation` (so the
        /// in-flight attempt aborts at its next fence) and parks its reason
        /// here; the worker runs it next, which is what keeps the newest
        /// codec and encode dimensions from being lost.
        var restartInFlight = false
        var restartPendingReason: String?
        /// Restart attempts run for this session. Diagnostics and regression
        /// tests; a session that needs many of them is a real failure signal.
        var restartAttempts: UInt64 = 0
    }
    private let sessionLock = OSAllocatedUnfairLock(initialState: SessionState())
    /// Serializes `VideoEncoder.suspend()` (from `pause`'s async task) against
    /// `VideoEncoder.resume()` (from synchronous `resume(from:)`). Lock order
    /// is strictly `encoderLifecycleLock` -> `sessionLock` (released before
    /// calling into VideoEncoder) -> VideoEncoder locks.
    private let encoderLifecycleLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private var encoder: VideoEncoder? {
        get { sessionLock.withLock { $0.encoder } }
        set { sessionLock.withLock { $0.encoder = newValue } }
    }
    private var encodeQueue: DispatchQueue? {
        get { sessionLock.withLock { $0.encodeQueue } }
        set { sessionLock.withLock { $0.encodeQueue = newValue } }
    }
    var codec: StreamCodec { sessionLock.withLock { $0.codec } }
    private var streamGeneration: UInt64 { sessionLock.withLock { $0.generation } }
    private var isStreaming: Bool { sessionLock.withLock { $0.isStreaming } }
    var idlePaused: Bool { sessionLock.withLock { $0.idlePaused } }
    /// Any native host sleep or screen-lock hold suspends transport/display activity.
    var displaySleeping: Bool { sessionLock.withLock { $0.hostSleeping } }
    private var currentStream: SCStream? { sessionLock.withLock { $0.stream } }
    private var currentStreamOutput: StreamOutput? { sessionLock.withLock { $0.streamOutput } }

    /// Generation + isStreaming fence in a single lock acquisition so callers
    /// never nest sessionLock.
    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        sessionLock.withLock { $0.isStreaming && !$0.idlePaused && $0.generation == gen }
    }

    /// Restart bookkeeping, read-only. Used by the log and by the regression
    /// tests that drive the real restart latch through an injected async gate.
    var restartDebugState: (generation: UInt64, inFlight: Bool, pending: Bool, attempts: UInt64) {
        sessionLock.withLock { ($0.generation, $0.restartInFlight, $0.restartPendingReason != nil, $0.restartAttempts) }
    }

    /// Test seam for the restart worker: awaited after the old stream has been
    /// stopped and before the replacement is published, so a regression test
    /// can hold a rebuild in flight and drive a competing request through the
    /// same latch production uses. Always nil in the app.
    var restartTestGate: (@Sendable () async -> Void)?

    /// Marks the session live without a real capture source. A unit test
    /// cannot create a CGVirtualDisplay, so this is the only way to exercise
    /// the restart latch itself; every restart it triggers then fails fast on
    /// the missing display ID, which is exactly the path the latch must
    /// survive. Internal for tests only.
    func markSessionLiveForTests() {
        sessionLock.withLock { $0.isStreaming = true }
    }

    /// Test seam: installs an encoder into `sessionLock` so pause/resume tests
    /// can prove `VideoEncoder.suspend()`/`resume()` wiring without a live display.
    func installEncoderForTests(_ encoder: VideoEncoder?) {
        sessionLock.withLock { $0.encoder = encoder }
    }

    /// Test seam: seeds/inspects the cached replay buffer so pause tests can
    /// prove pinned-memory release without a live capture source.
    func seedLastPixelBufferForTests(_ buffer: CVPixelBuffer?) {
        let boxed = buffer.map { PixelBufferBox(buffer: $0) }
        stateLock.withLock { $0.lastPixelBuffer = boxed?.buffer }
    }

    var hasCachedPixelBufferForTests: Bool {
        stateLock.withLock { $0.lastPixelBuffer != nil }
    }

    /// Requests one restart through the production latch. Test-only entry to
    /// the same path wake, codec negotiation and the stall monitor use.
    func requestRestartForTests(reason: String) {
        restartStream(reason: reason)
    }

    /// Drops the stream reference, but only when `gen` still owns it: a
    /// teardown that lost the race to a newer generation must not orphan the
    /// stream that generation built.
    @discardableResult
    private func clearStream(forGeneration gen: UInt64, includingDisplay: Bool = true) -> Bool {
        sessionLock.withLock { state -> Bool in
            guard state.generation == gen else { return false }
            state.stream = nil
            state.streamOutput = nil
            state.streamDelegate = nil
            state.samplingConfiguration = nil
            if includingDisplay { state.display = nil }
            return true
        }
    }

    /// True while no newer session has taken over and nothing is streaming, so
    /// a stop's cleanup still owns the resources it is about to release.
    private func isStoppedGeneration(_ gen: UInt64) -> Bool {
        sessionLock.withLock { !$0.isStreaming && $0.generation == gen }
    }

    /// Dedicated so the bound still fires when blocked work has used up every
    /// global-queue thread. That is exactly when a hang needs its timeout: a
    /// timer on a global queue stays silent there and the restart never ends.
    private static let boundedTimeoutQueue = DispatchQueue(
        label: "com.sidescreen.bounded-timeout",
        qos: .userInitiated
    )

    /// Hard wall-clock bound for an async API that is known to hang.
    /// `Task.sleep` cannot provide one: a throwing task group always awaits
    /// every child, and `cancelAll()` cannot un-park a hung XPC continuation,
    /// so the timeout branch could never be taken. The work runs unstructured
    /// so a hung call cannot keep the caller suspended.
    static func withBoundedTimeout<Value>(
        seconds: TimeInterval,
        description: String,
        operation: @escaping () async throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let oneShot = ContinuationOneShot(continuation)
            let budget = String(format: "%g", seconds)
            let timeoutWork = DispatchWorkItem {
                let timeout = NSError(
                    domain: "ScreenCapture",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "\(description) timed out after \(budget)s"]
                )
                if oneShot.finish(.failure(timeout)) {
                    debugLog("\(description) timed out after \(budget)s")
                }
            }
            boundedTimeoutQueue.asyncAfter(deadline: .now() + seconds, execute: timeoutWork)
            Task {
                do {
                    let value = try await operation()
                    timeoutWork.cancel()
                    if oneShot.finish(.success(value)) { return }
                    debugLog("\(description) completed after its timeout — result discarded")
                } catch {
                    timeoutWork.cancel()
                    if oneShot.finish(.failure(error)) { return }
                    debugLog("\(description) failed after its timeout: \(error.localizedDescription)")
                }
            }
        }
    }

    /// SCStream.startCapture legitimately takes seconds (2.6-13s measured on a
    /// 2800x1750 virtual display), so its bound is generous; the stop bound is
    /// short because a stop that has not landed in 5s is what leaks the
    /// encoder and its compression session.
    private static let captureStartTimeout: TimeInterval = 20
    private static let captureStopTimeout: TimeInterval = 5

    /// Bounded SCStream.startCapture. Returns false (and logs) on error or
    /// timeout so the caller can fall back instead of awaiting forever.
    private func startCapture(_ target: SCStream?, label: String) async -> Bool {
        guard let target else { return false }
        do {
            try await Self.withBoundedTimeout(
                seconds: Self.captureStartTimeout,
                description: "SCStream.startCapture(\(label))",
                operation: { try await target.startCapture() }
            )
            return true
        } catch {
            debugLog("SCStream startCapture(\(label)) failed: \(error)")
            return false
        }
    }

    /// Bounded SCStream.stopCapture. Never throws: a hung or failing stop must
    /// not strand the caller's cleanup.
    private func stopCapture(_ target: SCStream?, label: String) async {
        guard let target else { return }
        do {
            try await Self.withBoundedTimeout(
                seconds: Self.captureStopTimeout,
                description: "SCStream.stopCapture(\(label))",
                operation: { try await target.stopCapture() }
            )
        } catch {
            debugLog("SCStream stopCapture(\(label)) failed: \(error)")
        }
    }

    // ScreenCaptureKit invokes the output callback on the queue supplied to
    /// addStreamOutput. A dedicated high-priority serial queue keeps capture
    /// ordering deterministic and avoids competing with unrelated global
    /// work while the callback hands off to the encoder.
    private let sampleHandlerQueue = DispatchQueue(
        label: "com.sidescreen.capture.samples",
        qos: .userInteractive
    )

    /// Everything `SCStream.updateConfiguration` needs to rebuild the live
    /// configuration at a different `minimumFrameInterval`, snapshotted from
    /// the configuration `prepareStream` built. Pure value type so the
    /// step-down/restore construction is unit-testable without a stream.
    struct SamplingConfiguration: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: OSType
        let minimumFrameInterval: CMTime
        let queueDepth: Int
        let colorSpaceName: CFString?
        let showsCursor: Bool

        static func == (lhs: SamplingConfiguration, rhs: SamplingConfiguration) -> Bool {
            lhs.width == rhs.width
                && lhs.height == rhs.height
                && lhs.pixelFormat == rhs.pixelFormat
                && lhs.minimumFrameInterval == rhs.minimumFrameInterval
                && lhs.queueDepth == rhs.queueDepth
                && lhs.showsCursor == rhs.showsCursor
                && ((lhs.colorSpaceName as String?) == (rhs.colorSpaceName as String?))
        }
    }

    /// Static-screen sampling policy. After 2.5 s without a changed frame
    /// the stream steps down to `idleSamplingFPS` so ScreenCaptureKit /
    /// WindowServer stop waking at the display rate for identical pixels;
    /// the first changed (or keyframe-owed) frame restores the full
    /// interval. At 15 FPS the worst motion-detection latency is one idle
    /// interval (~67 ms).
    struct StaticScreenSamplingPolicy: Equatable {
        static let stepDownAfterNs: UInt64 = 2_500_000_000
        static let idleSamplingFPS = 15
        static var idleMinimumFrameInterval: CMTime {
            CMTime(value: 1, timescale: CMTimeScale(idleSamplingFPS))
        }

        enum Action: Equatable {
            case none
            case stepDown
            case restore
        }

        private(set) var isSteppedDown = false
        private var lastChangedNs: UInt64 = 0
        private var initialized = false

        mutating func observe(frameHasChanges: Bool?, keyframeOwed: Bool, nowNs: UInt64) -> Action {
            if !initialized {
                initialized = true
                lastChangedNs = nowNs
                return .none
            }
            let changed = keyframeOwed || frameHasChanges != false
            if changed {
                lastChangedNs = nowNs
                if isSteppedDown {
                    isSteppedDown = false
                    return .restore
                }
                return .none
            }
            if !isSteppedDown && nowNs &- lastChangedNs >= Self.stepDownAfterNs {
                isSteppedDown = true
                return .stepDown
            }
            return .none
        }

        /// Forced-keyframe path: a keyframe request must restore full-rate
        /// sampling immediately and reset the idle clock so the next clean
        /// frame does not immediately step back down.
        mutating func forceRestore(nowNs: UInt64) -> Bool {
            initialized = true
            lastChangedNs = nowNs
            guard isSteppedDown else { return false }
            isSteppedDown = false
            return true
        }
    }

    /// Pure, unit-testable state machine coordinating `SCStream.updateConfiguration`
    /// step-down and restore. Enforces generation ownership, single-flight
    /// execution, failure backoff (preventing tight retry storms), and base-rate
    /// comparison (never "step down" to a faster interval than the base rate).
    struct StaticScreenSamplingCoordinator: Equatable {
        static let initialFailureBackoffNs: UInt64 = 2_000_000_000
        static let maxFailureBackoffNs: UInt64 = 30_000_000_000

        private(set) var generation: UInt64 = 0
        private(set) var policy = StaticScreenSamplingPolicy()
        private(set) var appliedSteppedDown = false
        private(set) var inFlight = false
        private(set) var consecutiveFailures = 0
        private(set) var retryAfterNs: UInt64 = 0

        mutating func reset(generation: UInt64) {
            self.generation = generation
            self.policy = StaticScreenSamplingPolicy()
            self.appliedSteppedDown = false
            self.inFlight = false
            self.consecutiveFailures = 0
            self.retryAfterNs = 0
        }

        mutating func observe(frameHasChanges: Bool?, keyframeOwed: Bool, nowNs: UInt64) -> Bool {
            _ = policy.observe(frameHasChanges: frameHasChanges, keyframeOwed: keyframeOwed, nowNs: nowNs)
            return needsSync(nowNs: nowNs)
        }

        mutating func forceRestore(nowNs: UInt64) -> Bool {
            _ = policy.forceRestore(nowNs: nowNs)
            // Always allow an immediate restore attempt even if an earlier
            // step-down failed with backoff.
            if !policy.isSteppedDown && appliedSteppedDown {
                retryAfterNs = 0
                return !inFlight
            }
            return false
        }

        func needsSync(nowNs: UInt64) -> Bool {
            guard !inFlight, policy.isSteppedDown != appliedSteppedDown else { return false }
            return nowNs >= retryAfterNs
        }

        /// Claim a single-flight update for `generation` if desired != applied
        /// and the target interval is actually slower when stepping down.
        mutating func beginSync(
            generation: UInt64,
            baseMinimumFrameInterval: CMTime,
            nowNs: UInt64
        ) -> Bool? {
            guard generation == self.generation, needsSync(nowNs: nowNs) else { return nil }
            let desired = policy.isSteppedDown
            if desired && CMTimeCompare(StaticScreenSamplingPolicy.idleMinimumFrameInterval, baseMinimumFrameInterval) <= 0 {
                return nil
            }
            inFlight = true
            return desired
        }

        /// Record completion of an update for `generation`. Stale-generation
        /// completions are completely ignored so they cannot clear or clobber
        /// the current generation's `inFlight` or `appliedSteppedDown`.
        /// Returns true if a follow-up sync should run immediately (only on
        /// success when desired flipped while this update was in flight).
        mutating func finishSync(
            generation: UInt64,
            appliedSteppedDown applied: Bool,
            succeeded: Bool,
            nowNs: UInt64
        ) -> Bool {
            guard generation == self.generation else { return false }
            inFlight = false
            if succeeded {
                appliedSteppedDown = applied
                consecutiveFailures = 0
                retryAfterNs = 0
                return policy.isSteppedDown != appliedSteppedDown
            } else {
                consecutiveFailures += 1
                let shift = min(consecutiveFailures - 1, 4)
                let backoff = min(Self.initialFailureBackoffNs << shift, Self.maxFailureBackoffNs)
                retryAfterNs = nowNs &+ backoff
                return false
            }
        }
    }

    private struct FrameMonitorState {
        /// Last `.complete` callback — the only status that carries final
        /// pixels. Silence here is normal: ScreenCaptureKit stops delivering
        /// callbacks on an unchanged display, and macOS does not send one even
        /// then, so the monitor must not read it as a failure on its own.
        var lastFrameTime: DispatchTime?
        var hasReceivedFirstFrame = false
        var acceptingFrames = false
        var fallbackActive = false
        /// Last buffer handed to the encoder. Stored here (not in a bare
        /// property) because it is retained across queue boundaries and read
        /// from the network and main queues: a lock-free load racing a store
        /// can release the buffer early and the next dereference faults.
        var lastPixelBuffer: CVPixelBuffer?
        var captureCallbacks: UInt64 = 0
        var idleCallbacks: UInt64 = 0
        var nonCompleteCallbacks: UInt64 = 0
        var dirtyRectSkips: UInt64 = 0
        var pendingEncodeSkips: UInt64 = 0
        var missingImageBufferCallbacks: UInt64 = 0
        var misSizedHdrFrames: UInt64 = 0
        var encodeSubmissions: UInt64 = 0
        /// Static-screen step-down state owned by the active capture generation.
        var samplingCoordinator = StaticScreenSamplingCoordinator()
    }

    private struct CaptureCadenceSnapshot {
        let callbacks: UInt64
        let idleCallbacks: UInt64
        let nonCompleteCallbacks: UInt64
        let dirtyRectSkips: UInt64
        let pendingEncodeSkips: UInt64
        let missingImageBufferCallbacks: UInt64
        let misSizedHdrFrames: UInt64
        let encodeSubmissions: UInt64
    }

    /// A built-but-unpublished capture source. The caller owns it until it
    /// either publishes it under its generation or tears it down; nothing
    /// shared can observe a half-built stream.
    private struct PreparedStream {
        let stream: SCStream
        let output: StreamOutput
        let delegate: StreamDelegate
        let samplingBase: SamplingConfiguration
    }

    private struct KeyframeRequestState {
        var pendingEncoderCreationRequest = false
        var lastKeyframeOrReplayRequestNs: UInt64 = 0
    }
    private let keyframeRequestLock = OSAllocatedUnfairLock(initialState: KeyframeRequestState())
    private static let keyframeRequestThrottleNs: UInt64 = 500_000_000

    /// Cached CFString key: `object(forKey:)` bridges a Swift String to
    /// NSString on every callback, and the status check runs before any lock
    /// or signpost on the hottest path (non-complete frames dominate a static
    /// screen).
    private static let frameStatusKey = SCStreamFrameInfo.status.rawValue as CFString

    static func frameStatus(_ attachments: NSDictionary?) -> SCFrameStatus? {
        guard let attachments else { return nil }
        let dictionary = attachments as CFDictionary
        let key = Unmanaged.passUnretained(frameStatusKey).toOpaque()
        guard let rawPointer = CFDictionaryGetValue(dictionary, key) else { return nil }
        let value = Unmanaged<AnyObject>.fromOpaque(rawPointer).takeUnretainedValue()
        if CFGetTypeID(value) == CFNumberGetTypeID() {
            var rawValue: Int = 0
            if CFNumberGetValue(unsafeBitCast(value, to: CFNumber.self), .nsIntegerType, &rawValue) {
                return SCFrameStatus(rawValue: rawValue)
            }
        }
        return value as? SCFrameStatus
    }

    // Main-thread-only state
    private var frameMonitorTimer: DispatchSourceTimer?
    private var restartAttempted = false
    private struct ObserverState: @unchecked Sendable {
        var workspaceObservers: [NSObjectProtocol] = []
        var distributedObservers: [NSObjectProtocol] = []
        var wakeGeneration: UInt64 = 0
        var wakeRestartPending = false
        var pendingWakeReasons: Set<PauseReason> = []
    }
    private let observerLock = OSAllocatedUnfairLock(initialState: ObserverState())

    // Display-sleep assertion held while streaming (see createDisplaySleepAssertion)
    private struct AssertionState {
        var id: IOPMAssertionID = IOPMAssertionID(0)
        var held = false
    }
    private let assertionLock = OSAllocatedUnfairLock(initialState: AssertionState())

    // Streaming parameters (saved for restart)
    private weak var currentServer: StreamingServer?
    private var currentBitrateMbps: Int = 20
    private var currentQuality: String = "medium"
    private var currentGamingBoost: Bool = false
    private var currentFrameRate: Int = 60
    private var currentBitrateCapMbps: Int?

    /// Preferences are read once per capture session instead of from the
    /// ScreenCaptureKit callback for every frame. These values change only
    /// when a stream is restarted, which keeps the 60/120-FPS path free of
    /// synchronized UserDefaults lookups.
    private struct FramePipelineFlags {
        let wireless: Bool
        let patternActive: Bool
        let ditherEnabled: Bool
        let hdrEnabled: Bool
        let mutatesCapturedPixels: Bool
        let skipsIdenticalFrames: Bool
        let usbAdaptiveMaxFPS: Int
        let usbAdaptiveEnabled: Bool
        /// Experiment knobs sampled once at session start. The frame path
        /// never touches `UserDefaults`.
        let ditherKnobs: DitherPass.Knobs
        let frameSkipperKeepaliveNs: UInt64
        let patternKind: String
        let patternFilePath: String
        let hdrSourceFullRange: Bool
    }
    private var pipelineFlags = FramePipelineFlags(
        wireless: false,
        patternActive: false,
        ditherEnabled: false,
        hdrEnabled: false,
        mutatesCapturedPixels: false,
        skipsIdenticalFrames: false,
        usbAdaptiveMaxFPS: 60,
        usbAdaptiveEnabled: false,
        ditherKnobs: DitherPass.Knobs(ampMax: 1, kQ16: 88, budgetUs: 4000),
        frameSkipperKeepaliveNs: 1_500_000_000,
        patternKind: "",
        patternFilePath: "",
        hdrSourceFullRange: false
    )

    /// Callback when capture method changes (e.g. SCStream → CGDisplayStream fallback)
    var onCaptureMethodChanged: ((String) -> Void)?
    var onDisplaySleepChanged: ((Bool) -> Void)?

    /// Force the encoder to emit an IDR keyframe on the next frame.
    /// If the encoder hasn't been created yet (request arrived before
    /// startStreaming), the request is stored and applied at encoder init.
    func requestKeyframe() {
        // A forced keyframe is a wakeup signal: restore full-rate sampling
        // immediately instead of waiting for the next dirty frame.
        restoreStaticSamplingForKeyframe()
        // FrameSkipper — every keyframe request also forces the next captured
        // frame through the skip gate (client connect on a static screen must
        // still receive a fresh IDR).
        FrameSkipper.forceNextFrame()
        if let encoder {
            encoder.requestKeyframe()
            return
        }
        keyframeRequestLock.withLock { $0.pendingEncoderCreationRequest = true }
    }

    /// Force a keyframe for the next captured frame, AND immediately re-encode
    /// the last cached frame as a forced keyframe if the display is currently
    /// idle. Without this, a client connecting during a static screen would
    /// wait up to one full GOP duration before its decoder could start.
    func requestKeyframeOrReplayCachedFrame(force: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        let shouldRequest = keyframeRequestLock.withLock { state -> Bool in
            if !force,
               state.lastKeyframeOrReplayRequestNs > 0,
               now - state.lastKeyframeOrReplayRequestNs < Self.keyframeRequestThrottleNs {
                return false
            }
            state.lastKeyframeOrReplayRequestNs = now
            return true
        }
        guard shouldRequest else { return }

        requestKeyframe()
        let generation = streamGeneration

        guard isCurrentGeneration(generation),
              let encoder, let cached = cachedPixelBuffer() else { return }

        let pts = CMTime(
            value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
            timescale: 1_000_000
        )

        encodeQueue?.async {
            let transportGeneration = WirelessTransportPressure.currentGeneration
            guard self.isCurrentGeneration(generation),
                  self.stateLock.withLock({ $0.acceptingFrames }),
                  self.encoder === encoder else { return }
            encoder.encode(pixelBuffer: cached, presentationTimeStamp: pts, transportGeneration: transportGeneration)
        }
    }

    /// A pixel buffer is not Sendable, so it crosses the lock inside a box —
    /// the box is the part the compiler can see is safe to hand over.
    private struct PixelBufferBox: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    /// The last captured buffer, read under the lock: a lock-free load racing
    /// the capture queue's store can hand the encoder a buffer that was
    /// already released.
    private func cachedPixelBuffer() -> CVPixelBuffer? {
        let box: PixelBufferBox? = stateLock.withLock { state in
            state.lastPixelBuffer.map { PixelBufferBox(buffer: $0) }
        }
        return box?.buffer
    }

    var displayWidth: Int {
        guard let id = virtualDisplayID else { return sessionLock.withLock { $0.display?.width ?? 0 } }
        return ScreenCapture.physicalSize(for: id).width
    }
    var displayHeight: Int {
        guard let id = virtualDisplayID else { return sessionLock.withLock { $0.display?.height ?? 0 } }
        return ScreenCapture.physicalSize(for: id).height
    }

    func encodeSize(for codec: StreamCodec) -> (width: Int, height: Int) {
        let logical = (width: displayWidth, height: displayHeight)
        let encodeScale = UserDefaults.standard.object(forKey: "SideScreen_encodeScale") as? Double ?? 1.0
        let scale = min(max(encodeScale, 0.25), 1.0)
        var base = logical
        if scale < 1.0 {
            base = (width: (Int((Double(logical.0) * scale).rounded()) & ~1),
                    height: (Int((Double(logical.1) * scale).rounded()) & ~1))
        }
        // A reported limit is authoritative for both codecs: it is what the
        // client's own MediaCodec claims it can decode.
        if let limit = sessionLock.withLock({ $0.clientDecodeLimit }) {
            return CodecLimits.clamp(width: base.0, height: base.1,
                                     maxWidth: limit.width, maxHeight: limit.height)
        }
        switch codec {
        case .hevc: return base
        case .h264: return CodecLimits.clampForAvc(width: base.0, height: base.1)
        }
    }

    /// Returns physical pixel dimensions for a display ID.
    /// CGDisplayPixelsWide/High return logical pixels on HiDPI displays — use
    /// CGDisplayModeGetPixelWidth/Height to always get the true physical size.
    static func physicalSize(for displayID: CGDirectDisplayID) -> (width: Int, height: Int) {
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            let w = mode.pixelWidth
            let h = mode.pixelHeight
            if w > 0 && h > 0 { return (w, h) }
        }
        // Mode lookup failed — falling back to logical pixels (may be stale on HiDPI display)
        debugLog("physicalSize fallback for display \(displayID) — CGDisplayCopyDisplayMode returned nil")
        return (Int(CGDisplayPixelsWide(displayID)), Int(CGDisplayPixelsHigh(displayID)))
    }

    init() async throws {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        debugLog("ScreenCapture init — macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
    }

    /// Setup screen capture for a specific virtual display
    func setupForVirtualDisplay(
        _ displayID: CGDirectDisplayID,
        refreshRate: Int = 60,
        frameRateCap: Int? = nil,
        connectionMode: ConnectionMode = .usb
    ) async throws {
        self.virtualDisplayID = displayID
        self.refreshRate = refreshRate
        self.frameRateCap = frameRateCap
        self.connectionMode = connectionMode
        let display = try await setupDisplay()
        // Initial setup runs before any generation exists, so this publication
        // is unconditional. Every later rebuild goes through restartStream(),
        // which owns the generation fence.
        let prepared = try await prepareStream(display: display)
        sessionLock.withLock { state in
            state.display = display
            state.stream = prepared.stream
            state.streamOutput = prepared.output
            state.streamDelegate = prepared.delegate
            state.samplingConfiguration = prepared.samplingBase
        }
        await MainActor.run { registerWakeObservers() }
    }

    // MARK: - Display wake & screen-lock handling

    private static func isSessionScreenLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (info["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    private func registerWakeObservers() {
        let alreadyRegistered = observerLock.withLock { !$0.workspaceObservers.isEmpty || !$0.distributedObservers.isEmpty }
        guard !alreadyRegistered else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let transitions: [(Notification.Name, PauseReason, Bool)] = [
            (NSWorkspace.screensDidSleepNotification, .displaySleep, true),
            (NSWorkspace.screensDidWakeNotification, .displaySleep, false),
            (NSWorkspace.willSleepNotification, .systemSleep, true),
            (NSWorkspace.didWakeNotification, .systemSleep, false)
        ]
        let wsTokens: [NSObjectProtocol] = transitions.map { name, reason, sleeping in
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if sleeping {
                    self?.handleSleep(reason)
                } else {
                    self?.handleWake(reason)
                }
            }
        }
        let distributedCenter = DistributedNotificationCenter.default()
        let lockToken = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSleep(.screenLocked)
        }
        let unlockToken = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake(.screenLocked)
        }
        observerLock.withLock { state in
            state.workspaceObservers = wsTokens
            state.distributedObservers = [lockToken, unlockToken]
        }
        if Self.isSessionScreenLocked() {
            handleSleep(.screenLocked)
        }
    }

    private func unregisterWakeObservers() {
        let (wsTokens, distTokens) = observerLock.withLock { state -> ([NSObjectProtocol], [NSObjectProtocol]) in
            state.wakeGeneration &+= 1
            state.wakeRestartPending = false
            state.pendingWakeReasons.removeAll()
            let ws = state.workspaceObservers
            let dist = state.distributedObservers
            state.workspaceObservers.removeAll()
            state.distributedObservers.removeAll()
            return (ws, dist)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        wsTokens.forEach { workspaceCenter.removeObserver($0) }
        let distributedCenter = DistributedNotificationCenter.default()
        distTokens.forEach { distributedCenter.removeObserver($0) }
    }

    deinit {
        // Defensive: stopStreaming() already unregisters, but make sure a
        // dropped instance never leaves observer tokens behind.
        unregisterWakeObservers()
        releaseDisplaySleepAssertion()
        // A resumed DispatchSourceTimer keeps firing (and waking the main
        // queue) until cancelled; weak-self handlers turn it into a silent
        // process-lifetime leak if the owner is dropped without stopStreaming.
        frameMonitorTimer?.cancel()
        frameMonitorTimer = nil
    }

    private func handleSleep(_ reason: PauseReason) {
        // A new sleep cancels only its own queued wake, not a different
        // source's earlier wake (e.g. system wake followed by display sleep).
        observerLock.withLock { _ = $0.pendingWakeReasons.remove(reason) }
        enterHostSleep(for: reason)
    }

    private func handleWake(_ reason: PauseReason) {
        let generation: UInt64? = observerLock.withLock { state in
            state.pendingWakeReasons.insert(reason)
            guard !state.wakeRestartPending else { return nil }
            state.wakeRestartPending = true
            return state.wakeGeneration
        }
        guard let generation else { return }
        // Screen unlock needs no WindowServer display-republish delay if displays
        // never slept; sleep wakes still wait 2 s for WindowServer to settle.
        let delay: TimeInterval = reason == .screenLocked ? 0.25 : 2.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let reasons: Set<PauseReason>? = self.observerLock.withLock { state in
                guard state.wakeGeneration == generation else { return nil }
                state.wakeRestartPending = false
                let pending = state.pendingWakeReasons
                state.pendingWakeReasons.removeAll()
                return pending
            }
            guard let reasons, !reasons.isEmpty else { return }
            var releasedHold = false
            for wakeReason in reasons {
                if self.leaveHostSleep(for: wakeReason) { releasedHold = true }
            }
            // Preserve wake recovery for a stream that missed the sleep event.
            guard !releasedHold, !self.idlePaused, self.hasLiveCaptureSource else { return }
            self.restartStream(reason: "host wake")
            self.setRestartAttempted(false)
        }
    }

    private var hasLiveCaptureSource: Bool {
        sessionLock.withLock { $0.stream != nil || $0.cgDisplayStream != nil }
    }

    // MARK: - SCShareableContent with timeout

    /// Bounded SCShareableContent. `excludingDesktopWindows` hangs on some
    /// builds (Apple bug FB12114396), so the caller's await must be able to
    /// unblock on a timer instead of waiting on the hung XPC call.
    private func getShareableContentWithTimeout(seconds: Int = 10) async throws -> SCShareableContent {
        try await Self.withBoundedTimeout(
            seconds: TimeInterval(seconds),
            description: "SCShareableContent.excludingDesktopWindows (possible Apple bug FB12114396)",
            operation: {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
        )
    }

    // MARK: - Display setup

    /// Resolves the capture target. Returns the display instead of publishing
    /// it: a rebuild can spend tens of seconds in here, and a caller whose
    /// generation was superseded in the meantime must be able to drop the
    /// result rather than overwrite the state a newer stream owns.
    private func setupDisplay(isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> SCDisplay {
        guard let virtualDisplayID = virtualDisplayID else {
            throw NSError(domain: "ScreenCapture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Virtual display ID not set"])
        }

        for attempt in 1...5 {
            if isCancelled() { throw CancellationError() }
            let content: SCShareableContent
            do {
                content = try await getShareableContentWithTimeout(seconds: 10)
            } catch {
                debugLog("SCShareableContent attempt \(attempt) failed: \(error.localizedDescription)")
                if attempt < 5 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                throw error
            }

            debugLog("SCShareableContent returned \(content.displays.count) displays: \(content.displays.map { $0.displayID })")

            if let virtualDisplay = content.displays.first(where: { $0.displayID == virtualDisplayID }) {
                debugLog("Capturing virtual display: \(virtualDisplay.width)x\(virtualDisplay.height) (ID: \(virtualDisplayID))")
                return virtualDisplay
            }

            if attempt < 5 {
                debugLog("Virtual display \(virtualDisplayID) not found in attempt \(attempt), retrying...")
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        throw NSError(domain: "ScreenCapture", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Virtual display with ID \(virtualDisplayID) not found after 5 attempts"])
    }

    // MARK: - Stream setup

    /// IOSurface queue depth derived from the session instead of a fixed 4.
    /// Worst-case retention holds 2 in-flight encodes + 1 `lastPixelBuffer`
    /// replay cache = 3 surfaces, so USB ≤60 FPS uses 3 (saving ~7.4 MB of
    /// pinned unified memory without starving ScreenCaptureKit), while high-FPS
    /// USB (>60 FPS) and wireless keep 4 for extra capture-to-VT slack.
    static func queueDepth(connectionMode: ConnectionMode, fps: Int) -> Int {
        switch connectionMode {
        case .wireless:
            return 4
        case .usb:
            return fps > 60 ? 4 : 3
        }
    }

    /// Builds the configuration handed to `SCStream.updateConfiguration`:
    /// identical to the snapshot except for the sampling interval.
    static func samplingConfiguration(from base: SamplingConfiguration, minimumFrameInterval: CMTime) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = base.width
        config.height = base.height
        config.pixelFormat = base.pixelFormat
        config.minimumFrameInterval = minimumFrameInterval
        config.queueDepth = base.queueDepth
        config.showsCursor = base.showsCursor
        config.capturesAudio = false
        config.scalesToFit = false
        config.backgroundColor = .clear
        if let colorSpaceName = base.colorSpaceName {
            config.colorSpaceName = colorSpaceName
        }
        return config
    }

    static func minimumFrameInterval(targetFPS: Int, displayFPS: Int, connectionMode: ConnectionMode) -> CMTime {
        // When targetFPS matches the virtual display's native refresh rate (on
        // either USB or Wi-Fi), a 1/targetFPS minimum can alias against vsync
        // and drop slightly early changed frames (~50 fps on 60 Hz). Giving
        // ScreenCaptureKit 2x sampling headroom eliminates that aliasing while
        // the display and dirty-rect gate still bound actual frame production.
        let samplingFPS = targetFPS == displayFPS ? targetFPS * 2 : targetFPS
        return CMTime(value: 1, timescale: CMTimeScale(max(1, samplingFPS)))
    }

    /// Builds a fully wired stream and hands ownership to the caller. Nothing
    /// is published here, so a caller that loses its generation race can
    /// explicitly tear the result down instead of leaving a live
    /// ScreenCaptureKit stream and its IOSurfaces unreachable.
    private func prepareStream(display: SCDisplay) async throws -> PreparedStream {
        guard virtualDisplayID != nil else {
            throw NSError(domain: "ScreenCapture", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Display not initialized"])
        }
        // Physical pixels for full Retina sharpness, clamped when H.264 (SCStream scales)
        let (width, height) = encodeSize(for: codec)
        // EXP-FORK: HDR mode — the converter's buffer pool is sized by the
        // first session that calls ensureSetup, and codec negotiation can
        // change the encode size on every restart, so re-arm it here with the
        // size this stream is actually configured for. Uses the session's
        // cached flag so a mid-session preference toggle cannot desync the
        // pool from the encoder's VUI.
        HDRConverter.ensurePool(width: width, height: height)
        // EXP-FORK: SideScreen_exp_fps caps the capture cadence (e.g. 90) —
        // a stable 90 beats a jittery 120 when the pipeline can't hold 120.
        let expFps = UserDefaults.standard.integer(forKey: "SideScreen_exp_fps")
        let requestedFps = expFps > 0 ? expFps : refreshRate
        let fps = min(max(1, requestedFps), min(frameRateCap ?? 240, 240))

        let output = StreamOutput()

        let delegate = StreamDelegate()
        delegate.onStreamError = { [weak self, weak delegate] _ in
            guard let self, let delegate,
                  self.sessionLock.withLock({ $0.isStreaming && !$0.idlePaused && $0.streamDelegate === delegate }) else { return }
            debugLog("StreamDelegate error callback — attempting fallback")
            let alreadyActive = self.stateLock.withLock { $0.fallbackActive }
            if !alreadyActive {
                self.attemptFallbackCapture()
            }
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = Self.minimumFrameInterval(
            targetFPS: fps,
            displayFPS: refreshRate,
            connectionMode: connectionMode
        )
        // The normal 8-bit SDR path is video-range so the sender agrees with
        // Android's hardware decoder conversion. `8bit` remains an explicit
        // full-range A/B control; `10bit` remains the Main10 video-range path.
        let capturePixelFormat = VideoColorProfile.configuredCapturePixelFormat()
        config.pixelFormat = capturePixelFormat
        debugLog("Stream color profile: \(VideoColorProfile.rangeName(capturePixelFormat))")

        // EXP-FORK knob (absent = no explicit color-space override):
        //   SideScreen_exp_colorSpace "displayP3" | "bt2020" | "srgb"
        if let colorSpaceName = EncodedColorProfile.cgColorSpaceName {
            config.colorSpaceName = colorSpaceName
        } else if UserDefaults.standard.string(forKey: "SideScreen_exp_colorSpace") == "srgb" {
            config.colorSpaceName = "kCGColorSpaceSRGB" as CFString
        }
        config.showsCursor = true
        // Session-derived IOSurface depth: 3 frees ~7.4 MB of pinned memory at
        // USB ≤60 FPS without starving 2-in-flight encode + cached replay;
        // >60 FPS USB and wireless keep 4 for extra capture-to-VT slack.
        config.queueDepth = Self.queueDepth(connectionMode: connectionMode, fps: fps)
        config.capturesAudio = false
        config.backgroundColor = .clear
        config.scalesToFit = false

        let samplingBase = SamplingConfiguration(
            width: width,
            height: height,
            pixelFormat: capturePixelFormat,
            minimumFrameInterval: config.minimumFrameInterval,
            queueDepth: config.queueDepth,
            colorSpaceName: config.colorSpaceName,
            showsCursor: config.showsCursor
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: delegate)
        do {
            try scStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleHandlerQueue)
        } catch {
            // addStreamOutput is the last thing that can throw; the stream was
            // never published, so drop it here rather than letting it go out
            // of scope with an output installed.
            debugLog("SCStream addStreamOutput failed: \(error)")
            throw error
        }

        debugLog("Stream configured: \(width)x\(height) @ \(fps)fps (with delegate)")
        return PreparedStream(stream: scStream, output: output, delegate: delegate, samplingBase: samplingBase)
    }

    // MARK: - Static-screen sampling step-down

    /// Restores full-rate sampling for a forced keyframe. No-op unless the
    /// stream is currently stepped down.
    private func restoreStaticSamplingForKeyframe() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let shouldSync = stateLock.withLock { $0.samplingCoordinator.forceRestore(nowNs: nowNs) }
        if shouldSync {
            syncStaticSampling(generation: streamGeneration)
        }
    }

    /// Single-flight `SCStream.updateConfiguration` sync: snapshots the live
    /// stream under `sessionLock` FIRST, then claims `inFlight` under
    /// `stateLock` for that exact generation, wraps the XPC call in a bounded
    /// timeout, and ignores stale-generation completions completely.
    private func syncStaticSampling(generation: UInt64) {
        // Snapshot stream + base under sessionLock FIRST (never nested with
        // stateLock) so a stale generation never claims `inFlight`.
        let target: (stream: SCStream, base: SamplingConfiguration)? = sessionLock.withLock { state in
            guard state.isStreaming, !state.idlePaused, state.generation == generation,
                  let stream = state.stream, let base = state.samplingConfiguration else { return nil }
            return (stream, base)
        }
        guard let target else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let launchSteppedDown: Bool? = stateLock.withLock { state in
            state.samplingCoordinator.beginSync(
                generation: generation,
                baseMinimumFrameInterval: target.base.minimumFrameInterval,
                nowNs: nowNs
            )
        }
        guard let launchSteppedDown else { return }

        let interval = launchSteppedDown
            ? StaticScreenSamplingPolicy.idleMinimumFrameInterval
            : target.base.minimumFrameInterval
        let config = Self.samplingConfiguration(from: target.base, minimumFrameInterval: interval)
        let stream = target.stream
        let steppedDown = launchSteppedDown
        Task { [weak self] in
            guard let self else { return }
            let succeeded: Bool
            do {
                try await Self.withBoundedTimeout(seconds: 5, description: "SCStream static sampling update") {
                    try await stream.updateConfiguration(config)
                }
                succeeded = true
                debugLog(steppedDown
                    ? "Static screen: sampling stepped down to \(StaticScreenSamplingPolicy.idleSamplingFPS) FPS"
                    : "Static screen: full-rate sampling restored")
            } catch {
                succeeded = false
                // Fail-safe: keep streaming at the current interval; backoff
                // prevents tight retry loops if SCK keeps rejecting updates.
                debugLog("Static-screen sampling update failed — keeping current interval: \(error.localizedDescription)")
            }
            let finishedNs = DispatchTime.now().uptimeNanoseconds
            let followUp = self.stateLock.withLock { state in
                state.samplingCoordinator.finishSync(
                    generation: generation,
                    appliedSteppedDown: steppedDown,
                    succeeded: succeeded,
                    nowNs: finishedNs
                )
            }
            // Only recurse immediately on success when desired flipped while
            // this update was in flight; failures wait on exponential backoff.
            if followUp {
                self.syncStaticSampling(generation: generation)
            }
        }
    }

    // MARK: - Shared frame handler (used by both startStreaming and restartStream)

    private func configureFrameHandler(label: String, output: StreamOutput, generation: UInt64) {
        // Encode submission is bulk work behind the capture callback; the
        // callback queue keeps .userInteractive for delivery ordering, this
        // serial queue runs at .userInitiated so it stops competing with
        // interactive WindowServer work at high refresh rates.
        let queue = DispatchQueue(label: "encodeQueue.\(label)", qos: .userInitiated)
        // A fresh counter per session: the previous encode queue can still be
        // draining blocks that decrement the old counter, so sharing one
        // counter let it go negative and disabled backpressure for the rest of
        // the session.
        let backpressure = EncodeBackpressure()
        encodeQueue = queue
        stateLock.withLock { state in
            state.lastPixelBuffer = nil
            state.samplingCoordinator.reset(generation: generation)
        }
        let sessionFlags = pipelineFlags
        let sessionCodec = codec
        let sessionSize = encodeSize(for: sessionCodec)

        output.onFrameReceived = { [weak self, weak output] sampleBuffer in
            guard let self, let output else { return }
            // Fast path: frame status is read before any lock or signpost.
            // `.started` is a warmup frame with no final pixels, and
            // `.idle` / `.blank` mean no new IOSurface arrived. None of them
            // may count as liveness or reach the encoder; however, feeding
            // `.idle` callbacks into `StaticScreenSamplingPolicy` lets SCStream
            // step down from 120/240 Hz sampling to 15 FPS when macOS signals a
            // static display via `.idle` instead of clean `.complete` frames.
            let attachments = CaptureDirtyRectGate.attachments(for: sampleBuffer)
            let frameStatus = Self.frameStatus(attachments)
            if frameStatus != .complete {
                let isIdle = frameStatus == .idle
                if isIdle || sessionFlags.wireless {
                    let idleSnapshot = self.sessionLock.withLock { state -> (current: Bool, encoder: VideoEncoder?) in
                        let current = state.streamOutput === output
                            && state.isStreaming
                            && !state.idlePaused
                            && state.generation == generation
                        return (current, state.encoder)
                    }
                    if idleSnapshot.current {
                        let keyframeOwed = isIdle ? (idleSnapshot.encoder?.hasPendingKeyframe == true) : false
                        let nowNs = isIdle ? DispatchTime.now().uptimeNanoseconds : 0
                        let shouldSyncSampling = self.stateLock.withLock { state -> Bool in
                            if sessionFlags.wireless {
                                state.captureCallbacks &+= 1
                                if isIdle { state.idleCallbacks &+= 1 }
                                state.nonCompleteCallbacks &+= 1
                            }
                            guard isIdle, !sessionFlags.mutatesCapturedPixels else { return false }
                            return state.samplingCoordinator.observe(
                                frameHasChanges: false,
                                keyframeOwed: keyframeOwed,
                                nowNs: nowNs
                            )
                        }
                        if shouldSyncSampling {
                            self.syncStaticSampling(generation: generation)
                        }
                    }
                }
                return
            }
            // One session-lock snapshot for the output identity, generation
            // fence and encoder reference: three separate acquisitions used
            // to guard the same callback.
            let sessionSnapshot = self.sessionLock.withLock { state -> (current: Bool, encoder: VideoEncoder?) in
                let current = state.streamOutput === output
                    && state.isStreaming
                    && !state.idlePaused
                    && state.generation == generation
                return (current, state.encoder)
            }
            guard sessionSnapshot.current else { return }
            // Spans the complete-frame callback, which is the only stage
            // this file owns. See FramePipelineSignpost for why.
            let pipelineSignpost = FramePipelineSignpost.beginInterval(FramePipelineSignpost.captureCallback, "frame")
            defer { FramePipelineSignpost.endInterval(FramePipelineSignpost.captureCallback, "frame", pipelineSignpost) }

            // Compute lock-free frame metadata up front so liveness, cadence,
            // dirty-rect accounting, and static-screen sampling all share a
            // single `stateLock` acquisition and a single clock read per frame.
            let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
            let hasImageBuffer = imageBuffer != nil
            let frameHasChanges = hasImageBuffer
                ? CaptureDirtyRectGate.frameHasChanges(attachments)
                : nil
            let keyframeOwed = hasImageBuffer && sessionSnapshot.encoder?.hasPendingKeyframe == true
            let dirtyRectSkip = hasImageBuffer
                && !keyframeOwed
                && CaptureDirtyRectGate.shouldSkip(
                    frameHasChanges: frameHasChanges,
                    mutatesCapturedPixels: sessionFlags.mutatesCapturedPixels
                )
            let nowNs = DispatchTime.now().uptimeNanoseconds

            // One coalesced critical section replaces the separate
            // acceptingFrames / cadence / liveness / static-sampling
            // acquisitions.
            let snapshot: (
                accepting: Bool,
                isFirst: Bool,
                cadence: CaptureCadenceSnapshot?,
                shouldSyncSampling: Bool
            )
            snapshot = self.stateLock.withLock { state -> (Bool, Bool, CaptureCadenceSnapshot?, Bool) in
                guard state.acceptingFrames else { return (false, false, nil, false) }
                state.captureCallbacks &+= 1
                state.lastFrameTime = DispatchTime(uptimeNanoseconds: nowNs)
                let isFirstFrame = !state.hasReceivedFirstFrame
                state.hasReceivedFirstFrame = true
                let cadence: CaptureCadenceSnapshot?
                if sessionFlags.wireless, state.captureCallbacks.isMultiple(of: 120) {
                    cadence = CaptureCadenceSnapshot(
                        callbacks: state.captureCallbacks,
                        idleCallbacks: state.idleCallbacks,
                        nonCompleteCallbacks: state.nonCompleteCallbacks,
                        dirtyRectSkips: state.dirtyRectSkips,
                        pendingEncodeSkips: state.pendingEncodeSkips,
                        missingImageBufferCallbacks: state.missingImageBufferCallbacks,
                        misSizedHdrFrames: state.misSizedHdrFrames,
                        encodeSubmissions: state.encodeSubmissions
                    )
                } else {
                    cadence = nil
                }
                guard hasImageBuffer else {
                    if sessionFlags.wireless {
                        state.missingImageBufferCallbacks &+= 1
                    }
                    return (true, isFirstFrame, cadence, false)
                }
                if dirtyRectSkip {
                    state.dirtyRectSkips &+= 1
                    let shouldSync = state.samplingCoordinator.observe(
                        frameHasChanges: false,
                        keyframeOwed: false,
                        nowNs: nowNs
                    )
                    return (true, isFirstFrame, cadence, shouldSync)
                }
                let shouldSync = state.samplingCoordinator.observe(
                    frameHasChanges: frameHasChanges,
                    keyframeOwed: keyframeOwed,
                    nowNs: nowNs
                )
                return (true, isFirstFrame, cadence, shouldSync)
            }
            guard snapshot.accepting else { return }
            let isFirst = snapshot.isFirst
            let cadence = snapshot.cadence

            if isFirst {
                debugLog("First frame received from SCStream (\(label))")
                let bufferSize = imageBuffer.map {
                    "\(CVPixelBufferGetWidth($0))x\(CVPixelBufferGetHeight($0))"
                } ?? "none"
                let contentRect = attachments?.object(forKey: SCStreamFrameInfo.contentRect.rawValue) ?? "missing"
                let contentScale = attachments?.object(forKey: SCStreamFrameInfo.contentScale.rawValue) ?? "missing"
                let scaleFactor = attachments?.object(forKey: SCStreamFrameInfo.scaleFactor.rawValue) ?? "missing"
                debugLog(
                    "SCStream frame geometry: buffer=\(bufferSize), " +
                    "contentRect=\(contentRect), contentScale=\(contentScale), " +
                    "scaleFactor=\(scaleFactor)"
                )
                self.setRestartAttempted(false)
                self.stopFrameMonitor()
                self.onCaptureMethodChanged?("SCStream")
            }
            if let cadence {
                debugLog(
                    "Capture cadence: callbacks=\(cadence.callbacks), " +
                    "idle=\(cadence.idleCallbacks), " +
                    "nonComplete=\(cadence.nonCompleteCallbacks), " +
                    "dirtySkips=\(cadence.dirtyRectSkips), " +
                    "pendingSkips=\(cadence.pendingEncodeSkips), " +
                    "missingImage=\(cadence.missingImageBufferCallbacks), " +
                    "misSizedHdr=\(cadence.misSizedHdrFrames), " +
                    "encodeSubmissions=\(cadence.encodeSubmissions)"
                )
            }

            if snapshot.shouldSyncSampling {
                self.syncStaticSampling(generation: generation)
            }

            guard let imageBuffer, !dirtyRectSkip else { return }

            // USB above 60 Hz: capture keeps sampling at the configured rate,
            // but the encode cadence follows USBAdaptiveLoadController's
            // 120 -> 90 -> 60 motion ladder under sustained pressure. Clean
            // frames never reach this point, so the pacer only paces motion;
            // the first changed frame after an idle spell always goes out.
            // A pending keyframe is the exception: the pacer would otherwise
            // drop the same clean frame the dirty-rect gate just let through.
            if !keyframeOwed,
               !sessionFlags.wireless,
               sessionFlags.usbAdaptiveEnabled,
               USBAdaptiveFramePacer.shared.shouldSkip(
                   frameHasChanges: frameHasChanges,
                   mutatesCapturedPixels: sessionFlags.mutatesCapturedPixels,
                   maxFPS: sessionFlags.usbAdaptiveMaxFPS,
                   adaptiveEnabled: true
               ) {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            // Skip-first ordering: every gate that can drop this frame runs
            // BEFORE any pixel mutation, so a skipped frame never pays for
            // dither/HDR work. Bypass FrameSkipper when pattern mode is active
            // (a moving desktop underneath a static pattern would otherwise
            // hash as changing even though the pattern output is static). Note:
            // under heavy load when DitherPass hits its wall-clock time budget,
            // pristine-identical frames skip cleanly instead of re-dithering.
            var skipperDecisionHash: UInt64?
            if sessionFlags.skipsIdenticalFrames && !sessionFlags.patternActive {
                let decision = FrameSkipper.decide(
                    imageBuffer,
                    keepaliveNs: sessionFlags.frameSkipperKeepaliveNs
                )
                if decision.skip && !keyframeOwed {
                    return  // identical content — skip encode+send
                }
                skipperDecisionHash = decision.hash
            }

            // Backpressure: admit at most 2 in-flight encodes.
            guard backpressure.admit() else {
                if sessionFlags.wireless {
                    self.stateLock.withLock { $0.pendingEncodeSkips &+= 1 }
                }
                return
            }
            var enqueued = false
            defer {
                if !enqueued { backpressure.release() }
            }

            // EXP-FORK: inject synthetic test patterns (SideScreen_exp_pattern)
            // so experiments measure known pixels, not the user's desktop.
            // Both kind and file path are session-cached; the pattern is pre-rendered.
            if sessionFlags.patternActive {
                PatternInjector.fill(
                    imageBuffer,
                    kind: sessionFlags.patternKind,
                    filePath: sessionFlags.patternFilePath
                )
            }
            // EXP-FORK: dither (SideScreen_exp_dither) — slope-adaptive
            // blue noise on the 8-bit Y plane, AFTER pattern injection
            // so injected patterns are measured dithered too.
            if sessionFlags.ditherEnabled {
                DitherPass.apply(imageBuffer, knobs: sessionFlags.ditherKnobs)
            }
            // EXP-FORK: HDR mode (SideScreen_exp_hdr) — convert 8-bit SDR to
            // 10-bit PQ/BT.2020 only for HEVC sessions. Never fall through and
            // encode 8-bit SDR under a PQ VUI when conversion fails.
            var toEncode = imageBuffer
            var hdrLeaseID: UInt64?
            if sessionFlags.hdrEnabled && sessionCodec == .hevc {
                // Lease ID comes back from convert directly — no second
                // buffer lookup on the frame path.
                guard let converted = HDRConverter.convertWithLease(imageBuffer) else {
                    debugLog("HDRConverter: convert returned nil — skipping frame to avoid PQ/SDR mismatch")
                    return
                }
                let hdr = converted.buffer
                hdrLeaseID = converted.leaseID
                if CVPixelBufferGetWidth(hdr) != sessionSize.width
                    || CVPixelBufferGetHeight(hdr) != sessionSize.height {
                    if let hdrLeaseID { HDRConverter.release(leaseID: hdrLeaseID) }
                    self.stateLock.withLock { $0.misSizedHdrFrames &+= 1 }
                    debugLog(
                        "HDRConverter: \(CVPixelBufferGetWidth(hdr))x\(CVPixelBufferGetHeight(hdr)) " +
                        "does not match encode size \(sessionSize.width)x\(sessionSize.height) — frame dropped"
                    )
                    return
                }
                toEncode = hdr
            }
            let frameToEncode = PixelBufferBox(buffer: toEncode)
            let cacheLeaseID = hdrLeaseID
            let admitted = self.sessionLock.withLock { session -> Bool in
                guard session.isStreaming, !session.idlePaused, session.generation == generation else { return false }
                self.stateLock.withLock { state in
                    // A recycled HDR pool slot is not safe to replay as a cached frame.
                    state.lastPixelBuffer = cacheLeaseID == nil ? frameToEncode.buffer : nil
                    if sessionFlags.wireless { state.encodeSubmissions &+= 1 }
                }
                return true
            }
            guard admitted else {
                if let hdrLeaseID { HDRConverter.release(leaseID: hdrLeaseID) }
                return
            }
            // Only now is the frame committed: record it with the skipper so
            // a frame dropped by backpressure/HDR/admission never poisons
            // the identical-frame baseline.
            if let skipperDecisionHash {
                FrameSkipper.noteSent(hash: skipperDecisionHash)
            }
            let queuedLeaseID = hdrLeaseID
            // The capture queue can begin the next hop before the encode
            // queue ends this one, so overlapping intervals need unique IDs.
            let hopSignpost = FramePipelineSignpost.beginInterval(FramePipelineSignpost.encodeQueueHop, "hop", uniqueID: true)
            queue.async {
                FramePipelineSignpost.endInterval(FramePipelineSignpost.encodeQueueHop, "hop", hopSignpost)
                // Stamp before validating capture so a concurrently retired frame cannot adopt the next transport.
                let transportGeneration = WirelessTransportPressure.currentGeneration
                // Coalesce generation check, encoder lookup, and acceptingFrames
                // under the established `sessionLock -> stateLock` hierarchy.
                let activeEncoder: VideoEncoder? = self.sessionLock.withLock { session in
                    guard session.isStreaming, !session.idlePaused, session.generation == generation,
                          let encoder = session.encoder else { return nil }
                    return self.stateLock.withLock { $0.acceptingFrames } ? encoder : nil
                }
                if let encoder = activeEncoder {
                    encoder.encode(
                        pixelBuffer: frameToEncode.buffer,
                        presentationTimeStamp: pts,
                        transportGeneration: transportGeneration,
                        hdrLeaseID: queuedLeaseID
                    )
                } else if let queuedLeaseID {
                    HDRConverter.release(leaseID: queuedLeaseID)
                }
                backpressure.release()
            }
            enqueued = true
        }
    }

    // MARK: - Start streaming

    func startStreaming(
        to server: StreamingServer?,
        bitrateMbps: Int = 20,
        quality: String = "medium",
        gamingBoost: Bool = false,
        frameRate: Int = 60,
        bitrateCapMbps: Int? = nil,
        frameRateCap: Int? = nil,
        connectionMode: ConnectionMode = .usb
    ) {
        // Read the built stream's output before publishing a live session: a
        // start without one would otherwise leave isStreaming = true with no
        // way to ever deliver a frame.
        guard let initialOutput = currentStreamOutput, let initialStream = currentStream else {
            debugLog("startStreaming skipped — capture was never set up")
            return
        }
        let sessionGeneration: UInt64 = sessionLock.withLock { state -> UInt64 in
            state.generation &+= 1
            state.isStreaming = true
            return state.generation
        }
        // Save parameters for potential restart
        currentServer = server
        self.frameRateCap = frameRateCap
        self.connectionMode = connectionMode
        // EXP-FORK: SideScreen_exp_fps cap applies to the encoder too (rate
        // control must expect the same cadence the capture actually delivers).
        let expFps = UserDefaults.standard.integer(forKey: "SideScreen_exp_fps")
        let requestedFrameRate = expFps > 0 ? expFps : frameRate
        let effFrameRate = min(max(1, requestedFrameRate), min(self.frameRateCap ?? 240, 240))
        // Every experiment knob is sampled exactly once here, at session
        // start. The frame path below never reads UserDefaults again.
        let patternKind = PatternInjector.cachedKind
        let patternFilePath = patternKind == "file" ? PatternInjector.cachedFilePath : ""
        let patternActive = !patternKind.isEmpty
        PatternInjector.resetSessionLogging()
        if !patternActive {
            // Pattern mode off: drop the cached RGBA PNG + pre-render (~27 MB).
            PatternInjector.releaseCachedPattern()
        }
        let ditherEnabled = DitherPass.enabled
        let usbMaxFPS = USBAdaptiveFramePacer.configuredMaxFPS()
        let usbAdaptiveEnabled = connectionMode == .usb && USBAdaptiveFramePacer.isEnabled(maxFPS: usbMaxFPS)
        let (width, height) = encodeSize(for: codec)
        // EXP-FORK: HDR mode — prepare the 10-bit converter pool + LUTs for the
        // capture size up front (first frame would race the encode otherwise).
        // The sampled flag is the session's single source of truth for both
        // capture conversion and the encoder's VUI/lease tracking.
        let hdrEnabled = HDRConverter.ensureSetup(width: width, height: height)
        pipelineFlags = FramePipelineFlags(
            wireless: connectionMode == .wireless,
            patternActive: patternActive,
            ditherEnabled: ditherEnabled,
            hdrEnabled: hdrEnabled,
            mutatesCapturedPixels: patternActive || ditherEnabled,
            skipsIdenticalFrames: FrameSkipper.enabled,
            usbAdaptiveMaxFPS: usbMaxFPS,
            usbAdaptiveEnabled: usbAdaptiveEnabled,
            ditherKnobs: DitherPass.Knobs.fromDefaults,
            frameSkipperKeepaliveNs: FrameSkipper.keepaliveNs,
            patternKind: patternKind,
            patternFilePath: patternFilePath,
            hdrSourceFullRange: VideoColorProfile.isFullRange(VideoColorProfile.configuredCapturePixelFormat())
        )
        currentBitrateCapMbps = bitrateCapMbps
        currentBitrateMbps = bitrateMbps
        currentQuality = quality
        currentGamingBoost = gamingBoost
        currentFrameRate = effFrameRate

        encoder = VideoEncoder(width: width, height: height, codec: codec, bitrateMbps: bitrateMbps, quality: quality, gamingBoost: gamingBoost, frameRate: effFrameRate, maxBitrateMbps: currentBitrateCapMbps, wireless: pipelineFlags.wireless)
        encoder?.onEncodedPacket = { [weak server] packet, timestamp, isKeyframe, transportGeneration in
            server?.sendPacket(packet, timestamp: timestamp, isKeyframe: isKeyframe, transportGeneration: transportGeneration)
        }
        if connectionMode == .usb {
            server?.onOversizedFrame = { [weak self] transportGeneration in
                guard let self else { return }
                let generation = self.streamGeneration
                self.encodeQueue?.async { [weak self] in
                    guard let self, self.isCurrentGeneration(generation),
                          self.stateLock.withLock({ $0.acceptingFrames }),
                          WirelessTransportPressure.currentGeneration == transportGeneration else { return }
                    self.encoder?.reduceBitrateForOversizedFrame()
                }
            }
        }

        // Apply any keyframe request that arrived before the encoder existed
        let shouldForceInitialKeyframe = keyframeRequestLock.withLock { state -> Bool in
            guard state.pendingEncoderCreationRequest else { return false }
            state.pendingEncoderCreationRequest = false
            return true
        }
        if shouldForceInitialKeyframe {
            encoder?.requestKeyframe()
        }

        // Reset frame monitor state
        stateLock.withLock { state in
            state.lastFrameTime = nil
            state.hasReceivedFirstFrame = false
            state.acceptingFrames = true
        }

        configureFrameHandler(label: "initial", output: initialOutput, generation: sessionGeneration)

        let streamToStart = initialStream
        Task {
            let shouldStart = await MainActor.run {
                guard self.isCurrentGeneration(sessionGeneration) else { return false }
                self.createDisplaySleepAssertion()
                return true
            }
            guard shouldStart else { return }
            // startCapture can take seconds. A Stop (or a restart) in that
            // window must not let this Task arm the monitor or engage the
            // CGDisplayStream fallback on a session that is no longer running.
            let started = await self.startCapture(streamToStart, label: "initial")
            guard isCurrentGeneration(sessionGeneration) else {
                debugLog("startStreaming(gen \(sessionGeneration)) superseded — monitor and fallback skipped")
                await self.stopCapture(streamToStart, label: "initial-abort")
                return
            }
            if started {
                debugLog("SCStream capture started — starting frame flow monitor (3s interval, 5s timeout)")
                startFrameMonitor()
            } else {
                debugLog("Attempting CGDisplayStream fallback due to start failure")
                attemptFallbackCapture()
            }
        }
    }

    // MARK: - Continuous frame-flow monitor

    private func startFrameMonitor() {
        // The monitor is main-queue state but is armed from Tasks that do not
        // run on main. Hopping keeps the create/assign/cancel sequence from
        // interleaving, which could leave a resumed-but-unreferenced timer
        // firing for the lifetime of the process.
        DispatchQueue.main.async {
            self.armFrameMonitor()
        }
    }

    private func armFrameMonitor() {
        guard isStreaming, !idlePaused else { return }
        // Idempotent swap: an arm that arrives while a timer is live cancels
        // the old one first, so exactly one timer can ever be live.
        stopFrameMonitor()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        // The 5 s stall threshold tolerates the slack: coalescing wakes
        // keeps the idle-class timer from waking the main queue 3-secondly.
        timer.schedule(deadline: .now() + 3.0, repeating: 3.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.frameMonitorTick()
        }
        timer.resume()
        frameMonitorTimer = timer
    }

    private func stopFrameMonitor() {
        if Thread.isMainThread {
            frameMonitorTimer?.cancel()
            frameMonitorTimer = nil
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.frameMonitorTimer?.cancel()
            self?.frameMonitorTimer = nil
        }
    }

    private func frameMonitorTick() {
        let isFallback = stateLock.withLock { $0.fallbackActive }
        guard !isFallback else {
            stopFrameMonitor()
            return
        }
        // The monitor is armed from a Task that has no thread affinity and
        // re-armed after every restart, so it must be fenced: an idle pause
        // stops the capture on purpose, and a torn-down session must not have
        // its "no frames yet" grace spent on recovery.
        guard isStreaming, !idlePaused else { return }

        // Only the initial grace is a failure signal: SCK never delivered a
        // complete frame after `startCapture` succeeded. Silence *after* a
        // frame is normal — ScreenCaptureKit stops delivering on an unchanged
        // display. Once any complete frame has arrived, disarm the monitor
        // until the next restart/resume (including in HDR mode, where
        // lastPixelBuffer is intentionally not cached).
        let (hasHadFrames, lastFrame) = stateLock.withLock {
            ($0.hasReceivedFirstFrame, $0.lastFrameTime)
        }
        if hasHadFrames {
            stopFrameMonitor()
            return
        }
        let stalled: Bool
        if let lastFrame {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - lastFrame.uptimeNanoseconds) / 1_000_000_000
            stalled = elapsed > 5.0
        } else {
            stalled = true
        }
        guard stalled else { return }

        debugLog("Frame flow stalled — no frames received after 5s, triggering recovery")
        if !restartAttempted {
            debugLog("Attempting SCStream restart...")
            restartStream(reason: "no frames after start")
        } else {
            debugLog("Restart already attempted — falling back to CGDisplayStream")
            stopFrameMonitor()
            attemptFallbackCapture()
        }
    }

    private func setRestartAttempted(_ value: Bool) {
        if Thread.isMainThread {
            restartAttempted = value
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.restartAttempted = value
        }
    }

    // MARK: - Capture pause and resume

    /// Pause capture+encode while no client is connected or displays sleep.
    /// Generation-guarded like restartStream so a rapid pause/resume race
    /// cannot strand capture in the wrong state. The frame monitor is stopped
    /// so its stall detector does not treat the pause as a dead stream.
    func pauseForIdle() { pause(for: .noClient) }

    func pauseForDisplaySleep() { enterHostSleep(for: .displaySleep) }
    func pauseForSystemSleep() { enterHostSleep(for: .systemSleep) }
    func pauseForScreenLock() { enterHostSleep(for: .screenLocked) }

    // These sleep/lock transitions are delivered serially on the main queue.
    private func enterHostSleep(for reason: PauseReason) {
        let wasSleeping = displaySleeping
        pause(for: reason)
        if !wasSleeping { onDisplaySleepChanged?(true) }
    }

    private func pause(for reason: PauseReason) {
        let pause = sessionLock.withLock { state -> (generation: UInt64, stream: SCStream?, encodeQueue: DispatchQueue?)? in
            guard state.isStreaming || reason != .noClient else { return nil }
            let wasPaused = state.idlePaused
            guard state.pauseReasons.insert(reason).inserted else { return nil }
            // Keep the cached replay frame across `.noClient` pauses so a
            // reconnecting tablet gets an immediate IDR instead of waiting
            // 2.6–13 s for SCStream rebuild; release it on host sleep/lock so
            // pre-sleep pixels are never replayed after wake.
            if reason != .noClient {
                stateLock.withLock { $0.lastPixelBuffer = nil }
            }
            guard state.isStreaming, !wasPaused else { return nil }
            state.generation &+= 1
            state.restartPendingReason = nil
            state.idleGeneration &+= 1
            stateLock.withLock { $0.fallbackActive = false }
            return (state.idleGeneration, state.stream, state.encodeQueue)
        }
        guard let pause else { return }
        let gen = pause.generation
        stopFrameMonitor()
        // A pause invalidates every liveness signal: the paused stream is
        // stopped and the resumed one is a different object.
        stateLock.withLock { $0.hasReceivedFirstFrame = false }
        stopFallbackDisplayStream(reason: "idle-pause")
        debugLog("IDLE: pausing capture (\(reason))")
        // No active display consumer needs to keep the Mac's displays awake.
        releaseDisplaySleepAssertion()
        Task {
            await self.stopCapture(pause.stream, label: "idle-pause(gen \(gen))")
            // Drain the capture queue before releasing dither scratch: the
            // pass holds its buffer lock for up to its per-frame budget, and
            // pause is called on the main thread. Keep the HDR pool across
            // transient pauses (it is released on stopStreaming after the
            // encoder is nil'd) so flaky reconnects do not churn a
            // retired+new 2x pool spike while the VT session is still live.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.sampleHandlerQueue.async { continuation.resume() }
            }
            DitherPass.releaseBuffers()
            if let queue = pause.encodeQueue {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    queue.async { continuation.resume() }
                }
            }
            // Serialize encoder teardown against synchronous `resume(from:)` so
            // a late pause task cannot suspend a freshly resumed session.
            let stillPaused = self.encoderLifecycleLock.withLock { _ -> Bool in
                let active: (paused: Bool, encoder: VideoEncoder?) = self.sessionLock.withLock { state in
                    guard state.isStreaming && state.idlePaused && state.idleGeneration == gen else {
                        return (false, nil)
                    }
                    return (true, state.encoder)
                }
                guard active.paused else { return false }
                active.encoder?.suspend()
                return true
            }
            if !stillPaused {
                // Superseded by a resume, which rebuilds the stream from
                // scratch — calling startCapture on a stopped SCStream fails
                // with SCStreamError.Code.attemptToStartStreamState (-3807).
                debugLog("IDLE: pause superseded — leaving the resume path in charge")
                return
            }
            debugLog("IDLE: capture paused — CPU sleep")
        }
    }

    /// Resume capture on client connect. The caller forces a keyframe /
    /// replays the cached frame right after when no display-sleep hold exists.
    func resumeFromIdle() { _ = resume(from: .noClient) }

    @discardableResult
    func resumeFromDisplaySleep() -> Bool { leaveHostSleep(for: .displaySleep) }

    @discardableResult
    func resumeFromSystemSleep() -> Bool { leaveHostSleep(for: .systemSleep) }

    @discardableResult
    func resumeFromScreenLock() -> Bool { leaveHostSleep(for: .screenLocked) }

    private func leaveHostSleep(for reason: PauseReason) -> Bool {
        let endingLastHostHold = sessionLock.withLock { state -> Bool in
            guard state.pauseReasons.contains(reason) else { return false }
            var remaining = state.pauseReasons
            remaining.remove(reason)
            return !remaining.contains(.displaySleep)
                && !remaining.contains(.systemSleep)
                && !remaining.contains(.screenLocked)
        }
        // Notify transport before capture requests the first post-wake IDR.
        if endingLastHostHold { onDisplaySleepChanged?(false) }
        return resume(from: reason)
    }

    private func resume(from reason: PauseReason) -> Bool {
        let (removed, shouldRestart) = sessionLock.withLock { state -> (Bool, Bool) in
            guard state.pauseReasons.remove(reason) != nil else { return (false, false) }
            guard state.isStreaming, !state.idlePaused else { return (true, false) }
            state.idleGeneration &+= 1
            return (true, true)
        }
        guard shouldRestart else { return removed }
        // Recreate the VideoToolbox session synchronously before requesting a
        // keyframe or replaying the cached frame, serialized against pause's
        // async suspend() so neither can leave the encoder in the wrong state.
        encoderLifecycleLock.withLock { _ in
            let encoderToResume: VideoEncoder? = sessionLock.withLock { state in
                guard state.isStreaming, !state.idlePaused else { return nil }
                return state.encoder
            }
            encoderToResume?.resume()
        }
        createDisplaySleepAssertion()
        requestKeyframe()
        // SCStream cannot be restarted once stopped (-3807), so a resume has
        // to build a fresh stream rather than call startCapture again.
        debugLog("IDLE: resuming capture — rebuilding SCStream")
        restartStream(reason: "resume from idle")
        // An idle resume is not a stall, so it must not consume the one-shot
        // restart budget the frame monitor spends on recovery.
        setRestartAttempted(false)
        return true
    }

    // MARK: - Stream restart

    /// Requests one rebuild of the capture source.
    ///
    /// Restart triggers genuinely overlap: display wake and the frame monitor
    /// arrive on main, `onCodecNegotiated` arrives on StreamingServer's network
    /// queue, and the idle resume arrives on main. Running them concurrently
    /// let a slower, already-superseded attempt publish its half-built
    /// `SCStream` over a newer generation's live one — leaking a started
    /// ScreenCaptureKit stream every time it raced, and leaving `currentStream`
    /// pointing at an object nothing ever stops.
    ///
    /// So requests are latched rather than run concurrently: each one bumps
    /// `generation` (which makes the in-flight attempt abort at its next
    /// fence) and records its reason; a single worker builds and publishes,
    /// then loops for the newest request if one arrived while it worked. The
    /// newest codec and encode dimensions therefore win — a coalesced request
    /// is never dropped, just applied later.
    private func restartStream(reason: String) {
        enum Latch {
            case start
            case fold
            case notStreaming
        }
        let latch: Latch = sessionLock.withLock { state -> Latch in
            guard state.isStreaming, !state.idlePaused else { return .notStreaming }
            state.generation &+= 1
            state.restartPendingReason = reason
            guard !state.restartInFlight else { return .fold }
            state.restartInFlight = true
            return .start
        }
        switch latch {
        case .notStreaming:
            debugLog("restartStream(\(reason)) skipped — not streaming")
            return
        case .fold:
            debugLog("restartStream(\(reason)) folded into the in-flight rebuild")
            return
        case .start:
            break
        }
        setRestartAttempted(true)
        Task { await self.runRestartWorker() }
    }

    private func runRestartWorker() async {
        while true {
            let request: (reason: String, gen: UInt64)? = sessionLock.withLock { state in
                guard state.isStreaming, !state.idlePaused else {
                    state.restartPendingReason = nil
                    return nil
                }
                guard let reason = state.restartPendingReason else { return nil }
                state.restartPendingReason = nil
                state.restartAttempts &+= 1
                return (reason, state.generation)
            }
            guard let request else {
                // Release the latch only while no newer request is parked, so a
                // request that lands between this check and the clear cannot be
                // left with nothing running it.
                let drained: Bool = sessionLock.withLock { state in
                    guard state.restartPendingReason == nil else { return false }
                    state.restartInFlight = false
                    return true
                }
                if drained { return }
                continue
            }
            await performRestart(reason: request.reason, gen: request.gen)
        }
    }

    /// One rebuild attempt. Owns every object it creates until either
    /// publication succeeds under `gen` or the object is explicitly stopped.
    private func performRestart(reason: String, gen: UInt64) async {
        guard isCurrentGeneration(gen) else { return }
        debugLog("restartStream(gen \(gen)) — \(reason)")

        // A live CGDisplayStream would keep encoding into the encoder being
        // rebuilt at the old dimensions while the new SCStream comes up.
        if stateLock.withLock({ $0.fallbackActive }) {
            debugLog("restartStream: stopping CGDisplayStream fallback before rebuilding SCStream")
            stopFallbackDisplayStream(reason: "restartStream")
            stateLock.withLock { $0.fallbackActive = false }
        }

        // Every liveness signal belongs to the stream being replaced.
        stateLock.withLock { state in
            state.hasReceivedFirstFrame = false
            state.lastFrameTime = nil
        }
        // Captured before the await: reading the live reference afterwards could
        // stop a stream a newer generation has already built.
        let streamToStop = currentStream
        await stopCapture(streamToStop, label: "restart(gen \(gen))")

        // A stopStreaming() or a newer restart superseded this one — do NOT
        // bring capture back up (would resurrect a stopped stream).
        guard isCurrentGeneration(gen) else {
            debugLog("restartStream(gen \(gen)) superseded after stopCapture — aborting")
            return
        }

        clearStream(forGeneration: gen)

        if let gate = restartTestGate {
            await gate()
        }

        do {
            let display = try await setupDisplay(isCancelled: { [weak self] in
                self?.isCurrentGeneration(gen) != true
            })
            let prepared = try await prepareStream(display: display)
            // Single fenced publication. Everything the stream needs lands in
            // one lock acquisition, so no observer can ever see a stream
            // without its output/delegate or vice versa, and a superseded
            // attempt cannot overwrite the state a newer generation owns.
            let published = sessionLock.withLock { state -> Bool in
                guard state.isStreaming, state.generation == gen else { return false }
                state.display = display
                state.stream = prepared.stream
                state.streamOutput = prepared.output
                state.streamDelegate = prepared.delegate
                state.samplingConfiguration = prepared.samplingBase
                return true
            }
            guard published else {
                debugLog("restartStream(gen \(gen)) superseded before publication — stopping the unstarted stream")
                await stopCapture(prepared.stream, label: "restart-abort(gen \(gen))")
                return
            }

            // Re-attach the encoding pipeline to the stream that was just
            // published (the previous output belonged to the replaced stream).
            configureFrameHandler(label: "restart", output: prepared.output, generation: gen)
            // Aborts stop the object this attempt owns, not a lookup by
            // generation: once a newer generation exists the lookup returns
            // nil by design, which used to leave this freshly built stream
            // running forever. A newer attempt may already have stopped it,
            // in which case stopCapture logs SCK's -3808 and moves on.
            guard isCurrentGeneration(gen) else {
                debugLog("restartStream(gen \(gen)) superseded before start — aborting")
                await stopCapture(prepared.stream, label: "restart-abort(gen \(gen))")
                return
            }

            let started = await startCapture(prepared.stream, label: "restart(gen \(gen))")
            guard isCurrentGeneration(gen) else {
                debugLog("restartStream(gen \(gen)) superseded after startCapture — aborting")
                await stopCapture(prepared.stream, label: "restart-abort(gen \(gen))")
                return
            }
            guard started else {
                debugLog("restartStream(gen \(gen)) could not start — falling back to CGDisplayStream")
                attemptFallbackCapture()
                return
            }

            debugLog("SCStream restarted — starting frame flow monitor")
            startFrameMonitor()
        } catch {
            debugLog("SCStream restart failed: \(error) — falling back to CGDisplayStream")
            if isCurrentGeneration(gen) {
                attemptFallbackCapture()
            } else {
                debugLog("restartStream(gen \(gen)) superseded before fallback — aborted")
            }
        }
    }

    // MARK: - Display-sleep assertion

    /// Keep the display awake while streaming. The captured surface is a
    /// virtual display; when the physical display idle-sleeps (pmset
    /// displaysleep), the virtual display stops producing frames and the
    /// cursor overlay is lost on wake. Holding
    /// kIOPMAssertionTypePreventUserIdleDisplaySleep avoids the whole
    /// sleep/wake transition; the wake observers above cover what it cannot
    /// (manual/forced sleep, lid close, display reconnects). Released in
    /// stopStreaming.
    private func createDisplaySleepAssertion() {
        assertionLock.withLock { state in
            guard !state.held else { return }
            let reason = "SideTab is streaming to an external tablet display" as CFString
            var assertionID = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &assertionID
            )
            if result == kIOReturnSuccess {
                state.id = assertionID
                state.held = true
                debugLog("Display-sleep assertion held — display stays awake while streaming")
            } else {
                debugLog("Failed to create display-sleep assertion: IOReturn \(result)")
            }
        }
    }

    private func releaseDisplaySleepAssertion() {
        assertionLock.withLock { state in
            guard state.held else { return }
            let result = IOPMAssertionRelease(state.id)
            if result != kIOReturnSuccess {
                debugLog("IOPMAssertionRelease failed: IOReturn \(result)")
            }
            state.held = false
            state.id = IOPMAssertionID(0)
            debugLog("Display-sleep assertion released")
        }
    }

    // MARK: - CGDisplayStream fallback

    private func attemptFallbackCapture() {
        guard let displayID = virtualDisplayID else {
            debugLog("Fallback skipped — no displayID")
            return
        }

        // Reserve fallback for the current running generation and capture the
        // SCStream it replaces before any newer attempt can publish its own.
        let attempt = sessionLock.withLock { state -> (generation: UInt64, stream: SCStream?, output: StreamOutput?)? in
            guard state.isStreaming, !state.idlePaused else { return nil }
            let reserved = stateLock.withLock { state -> Bool in
                guard !state.fallbackActive else { return false }
                state.fallbackActive = true
                return true
            }
            guard reserved else { return nil }
            return (state.generation, state.stream, state.streamOutput)
        }
        guard let attempt else { return }
        let gen = attempt.generation
        attempt.output?.onFrameReceived = nil
        let streamToStop = attempt.stream
        Task {
            await stopCapture(streamToStop, label: "fallback-teardown(gen \(gen))")
            // A display wake can rebuild a fresh stream while this teardown
            // waits inside stopCapture; dropping that new stream would end
            // capture silently for the rest of the session.
            if clearStream(forGeneration: gen, includingDisplay: false) {
                debugLog("CGDisplayStream fallback: SCStream torn down (gen \(gen))")
            } else {
                debugLog("CGDisplayStream fallback: SCStream teardown superseded (gen \(gen)) — new stream left running")
            }
        }

        // CGDisplayStream scales natively via outputWidth/Height, so the
        // AVC clamp applies here exactly as in the SCStream path.
        let (width, height) = encodeSize(for: codec)

        debugLog("CGDisplayStream fallback — display \(displayID) (\(width)x\(height))")

        let fallbackPixelFormat = VideoColorProfile.fallbackCapturePixelFormat()
        let pixelFormat = Int32(fallbackPixelFormat)
        debugLog("CGDisplayStream color profile: \(VideoColorProfile.rangeName(fallbackPixelFormat))")
        let queue = DispatchQueue(label: "com.sidescreen.cgdisplaystream", qos: .userInteractive)

        // Without kCGDisplayStreamShowCursor the fallback stream never
        // composites the cursor at all (the key defaults to false), so any
        // session that degrades to CGDisplayStream loses the pointer on the
        // tablet even when WindowServer is healthy. Honor the session FPS cap
        // via minimumFrameTime and route encodes through backpressure + encodeQueue.
        let effectiveFps = min(max(1, currentFrameRate), min(frameRateCap ?? 240, 240))
        let streamProps: [String: Any] = [
            CGDisplayStream.showCursor as String: true,
            CGDisplayStream.minimumFrameTime as String: 1.0 / Double(effectiveFps)
        ]
        let fallbackBackpressure = EncodeBackpressure()
        let identity = FallbackStreamBox()
        // Constant per-session values hoisted out of the per-frame handler:
        // the IOSurface attributes dictionary and the pacer flags snapshot.
        let pixelBufferAttrsCF: CFDictionary = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ] as CFDictionary
        let fallbackFlags = pipelineFlags

        guard let displayStream = CGDisplayStream(
            dispatchQueueDisplay: displayID,
            outputWidth: width,
            outputHeight: height,
            pixelFormat: pixelFormat,
            properties: streamProps as CFDictionary,
            queue: queue,
            handler: { [weak self] status, _, frameSurface, _ in
                autoreleasepool {
                    guard let self = self else { return }
                    if status == .stopped {
                        // Releasing a CGDisplayStream before this callback is
                        // documented as unsafe; the stop path waits for it. Only
                        // the stream this handler belongs to may be dropped — a
                        // replacement can already be published.
                        if let stopped = identity.load() {
                            self.releaseFallbackDisplayStream(stopped)
                        }
                        return
                    }
                    // .frameBlank means the display blanked but the IOSurface is
                    // still delivered — encoding it ships a black frame.
                    guard status == .frameComplete, let surface = frameSurface else { return }
                    // stopStreaming bumps the generation and clears acceptingFrames
                    // before CGDisplayStream.stop() finishes. Frames already queued
                    // on this callback must not encode into the session being torn
                    // down, or into the encoder a newer generation just installed.
                    guard self.isCurrentGeneration(gen),
                          self.stateLock.withLock({ $0.acceptingFrames }) else { return }

                    // Same pacing as the SCStream path: the fallback has no
                    // dirty-rect metadata (nil = motion), so the USB pacer
                    // bounds fallback encodes to the adaptive motion ladder.
                    if !fallbackFlags.wireless, fallbackFlags.usbAdaptiveEnabled,
                       USBAdaptiveFramePacer.shared.shouldSkip(
                           frameHasChanges: nil,
                           mutatesCapturedPixels: fallbackFlags.mutatesCapturedPixels,
                           maxFPS: fallbackFlags.usbAdaptiveMaxFPS,
                           adaptiveEnabled: true
                       ) {
                        return
                    }

                    guard fallbackBackpressure.admit() else { return }
                    var enqueued = false
                    defer { if !enqueued { fallbackBackpressure.release() } }

                    var unmanagedPB: Unmanaged<CVPixelBuffer>?
                    let cvReturn = CVPixelBufferCreateWithIOSurface(
                        kCFAllocatorDefault,
                        surface,
                        pixelBufferAttrsCF,
                        &unmanagedPB
                    )

                    guard cvReturn == kCVReturnSuccess, let pb = unmanagedPB?.takeRetainedValue() else { return }
                    let pts = CMClockGetTime(CMClockGetHostTimeClock())
                    let frameBox = PixelBufferBox(buffer: pb)
                    self.stateLock.withLock { $0.lastPixelBuffer = frameBox.buffer }
                    guard let targetQueue = self.encodeQueue else { return }
                    targetQueue.async { [weak self] in
                        defer { fallbackBackpressure.release() }
                        guard let self else { return }
                        let transportGeneration = WirelessTransportPressure.currentGeneration
                        guard self.isCurrentGeneration(gen),
                              self.stateLock.withLock({ $0.acceptingFrames }),
                          let encoder = self.encoder else { return }
                    encoder.encode(pixelBuffer: frameBox.buffer, presentationTimeStamp: pts, transportGeneration: transportGeneration)
                }
                enqueued = true
              }
            }
        ) else {
            debugLog("Failed to create CGDisplayStream — fallback unavailable")
            // This attempt owns the reservation: no newer fallback could have
            // taken it while the flag was set, so always release it.
            stateLock.withLock { $0.fallbackActive = false }
            return
        }

        identity.store(displayStream)
        let startResult = sessionLock.withLock { state -> CGError? in
            guard state.isStreaming, !state.idlePaused, state.generation == gen else { return nil }
            // Serialize start and publication with pause/stop. Leave any
            // separate stopping stream attached to its own callback.
            let result = displayStream.start()
            if result == .success {
                state.cgDisplayStream = displayStream
            } else {
                stateLock.withLock { $0.fallbackActive = false }
            }
            return result
        }
        guard let startResult else {
            stateLock.withLock { $0.fallbackActive = false }
            return
        }
        if startResult == .success {
            debugLog("CGDisplayStream fallback started successfully")
            onCaptureMethodChanged?("CGDisplayStream (fallback)")
        } else {
            debugLog("CGDisplayStream.start() failed: \(startResult)")
        }
    }

    /// Stops the CGDisplayStream and keeps that exact object until its handler
    /// has observed kCGDisplayStreamFrameStatusStopped — releasing before that
    /// callback is documented as unsafe. A newer fallback may be published
    /// while this stop is in flight; only `fallback` is eligible for release.
    private func stopFallbackDisplayStream(reason: String) {
        let fallback = sessionLock.withLock { state -> CGDisplayStream? in
            guard let stream = state.cgDisplayStream else { return nil }
            guard state.cgDisplayStreamStopping !== stream else { return nil }
            state.cgDisplayStreamStopping = stream
            return stream
        }
        guard let fallback else { return }
        debugLog("CGDisplayStream.stop() (\(reason)) — holding the stream until its stopped callback")
        fallback.stop()
        // Backstop: never hold a stopped stream open if the callback is lost.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self = self, self.releaseFallbackDisplayStream(fallback) else { return }
            debugLog("CGDisplayStream stopped callback never arrived — released on timeout")
        }
    }

    /// Drops `stopped` if it is still the published fallback or the object
    /// whose stop is in flight. Returns true only when the published stream
    /// was released, so a late callback cannot be mistaken for dropping the
    /// replacement that now occupies `cgDisplayStream`.
    @discardableResult
    private func releaseFallbackDisplayStream(_ stopped: CGDisplayStream) -> Bool {
        sessionLock.withLock { state -> Bool in
            let matchesStopping = state.cgDisplayStreamStopping === stopped
            let matchesCurrent = state.cgDisplayStream === stopped
            guard matchesStopping || matchesCurrent else { return false }
            if matchesStopping {
                state.cgDisplayStreamStopping = nil
            }
            if matchesCurrent {
                state.cgDisplayStream = nil
            }
            return matchesCurrent
        }
    }

    // MARK: - Settings update

    func updateEncoderSettings(bitrateMbps: Int, quality: String, gamingBoost: Bool) {
        encoder?.updateSettings(bitrateMbps: bitrateMbps, quality: quality, gamingBoost: gamingBoost)
    }

    /// Switch the wire codec. No-op when unchanged. When changed mid-stream,
    /// rebuilds the encoder at the codec's encode size and restarts capture so
    /// SCStream delivers buffers at the (possibly clamped) dimensions. The
    /// client's keyframe-request loop (force, 200 ms interval) bridges the
    /// restart gap — the decoder drops frames until the first new keyframe.
    /// Note: if the CGDisplayStream fallback is active, restartStream() stops
    /// the fallback first — two capture sources feeding one encoder at
    /// different sizes is worse than a brief SCStream gap — and re-enters the
    /// fallback by itself if SCStream still cannot start.
    /// Apply the per-connection negotiation result: stream codec plus the
    /// client's reported decoder ceiling. Rebuilds the encoder mid-session
    /// when either changes the encode setup (a codec switch, or a ceiling
    /// that alters the encode dimensions — issue #41).
    func negotiate(codec newCodec: StreamCodec, clientLimit: (width: Int, height: Int)?) {
        let (previousCodec, hasEncoder) = sessionLock.withLock { state -> (StreamCodec, Bool) in
            let prev = state.codec
            return (prev, state.encoder != nil)
        }
        let sizeBefore = encodeSize(for: previousCodec)
        let codecChanged = newCodec != previousCodec
        if codecChanged {
            debugLog("Switching stream codec: \(previousCodec) -> \(newCodec)")
        }
        sessionLock.withLock { state in
            state.codec = newCodec
            state.clientDecodeLimit = clientLimit
        }

        guard hasEncoder else { return }  // not streaming yet; startStreaming will pick both up

        let sizeAfter = encodeSize(for: newCodec)
        guard codecChanged || sizeBefore != sizeAfter else { return }
        if sizeBefore != sizeAfter {
            let limitDesc = clientLimit.map { "\($0.width)x\($0.height)" } ?? "none"
            debugLog("Encode size \(sizeBefore.width)x\(sizeBefore.height) -> \(sizeAfter.width)x\(sizeAfter.height) (client decoder limit: \(limitDesc))")
        }
        rebuildEncoder()
    }

    private func rebuildEncoder() {
        let activeCodec = codec
        let (width, height) = encodeSize(for: activeCodec)
        HDRConverter.ensurePool(width: width, height: height)
        let server = currentServer
        let newEncoder = VideoEncoder(width: width, height: height, codec: activeCodec, bitrateMbps: currentBitrateMbps, quality: currentQuality, gamingBoost: currentGamingBoost, frameRate: currentFrameRate, maxBitrateMbps: currentBitrateCapMbps, wireless: pipelineFlags.wireless)
        newEncoder.onEncodedPacket = { [weak server] packet, timestamp, isKeyframe, transportGeneration in
            server?.sendPacket(packet, timestamp: timestamp, isKeyframe: isKeyframe, transportGeneration: transportGeneration)
        }
        newEncoder.requestKeyframe()
        encoder = newEncoder
        // The dirty-rect gate and the USB pacer both drop clean frames. This
        // is the same contract as requestKeyframe(): the next captured frame
        // has to get through, or the client's reset decoder never sees an IDR.
        FrameSkipper.forceNextFrame()
        replayCachedKeyframe(on: newEncoder, width: width, height: height)

        restartStream(reason: "codec/limit changed")
    }

    /// Submits the last captured frame as the IDR a rebuild just requested.
    /// Runs against the active `encoder` identity rather than the pre-restart
    /// stream generation because `rebuildEncoder()` immediately triggers
    /// `restartStream()`, which advances `streamGeneration` asynchronously.
    private func replayCachedKeyframe(on encoder: VideoEncoder, width: Int, height: Int) {
        let expectedEncoderID = ObjectIdentifier(encoder)
        guard sessionLock.withLock({
            $0.isStreaming && !$0.idlePaused && $0.encoder.map(ObjectIdentifier.init) == expectedEncoderID
        }),
              let cached = cachedPixelBuffer() else { return }
        guard CVPixelBufferGetWidth(cached) == width,
              CVPixelBufferGetHeight(cached) == height else { return }
        // The cached buffer is always 8-bit (HDR frames are never cached). A
        // rebuild into an HDR HEVC session must convert it, or the replay IDR
        // would carry SDR pixels under a PQ VUI. The encoder owns the lease
        // once encode() is called; release it on every early exit.
        var bufferToEncode = cached
        var replayLeaseID: UInt64?
        if pipelineFlags.hdrEnabled && encoder.codec == .hevc {
            guard let converted = HDRConverter.convertWithLease(cached) else { return }
            bufferToEncode = converted.buffer
            replayLeaseID = converted.leaseID
        }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let buffer = bufferToEncode
        let leaseID = replayLeaseID
        encodeQueue?.async { [weak self] in
            guard let self else {
                if let leaseID { HDRConverter.release(leaseID: leaseID) }
                return
            }
            let transportGeneration = WirelessTransportPressure.currentGeneration
            guard self.sessionLock.withLock({
                $0.isStreaming && !$0.idlePaused && $0.encoder.map(ObjectIdentifier.init) == expectedEncoderID
            }),
                  self.stateLock.withLock({ $0.acceptingFrames }) else {
                if let leaseID { HDRConverter.release(leaseID: leaseID) }
                return
            }
            encoder.encode(
                pixelBuffer: buffer,
                presentationTimeStamp: pts,
                transportGeneration: transportGeneration,
                hdrLeaseID: leaseID
            )
        }
    }

    // MARK: - Stop streaming

    func stopStreaming() {
        // Invalidate any in-flight restart (incl. the delayed wake restart) so
        // it cannot resurrect capture after this stop.
        let stoppedGeneration: UInt64 = sessionLock.withLock { state -> UInt64 in
            state.isStreaming = false
            state.restartPendingReason = nil
            state.generation &+= 1
            state.pauseReasons.removeAll()
            state.idleGeneration &+= 1
            return state.generation
        }

        // Cancel frame flow monitor
        stopFrameMonitor()

        let streamToStop = currentStream
        let queueToDrain = encodeQueue
        currentStreamOutput?.onFrameReceived = nil
        stateLock.withLock { state in
            state.acceptingFrames = false
            state.lastFrameTime = nil
            state.hasReceivedFirstFrame = false
        }

        // Let the display idle-sleep normally again once we stop streaming.
        releaseDisplaySleepAssertion()

        // Stop CGDisplayStream fallback. Unconditional: a stream can still be
        // published while the flag was cleared by a racing failure path.
        stopFallbackDisplayStream(reason: "stopStreaming")
        stateLock.withLock { state in
            state.fallbackActive = false
        }
        setRestartAttempted(false)
        unregisterWakeObservers()

        // Stop capture before dropping the encoder and IOSurface-backed cache.
        // Drain both serial queues so callbacks already in flight cannot enqueue
        // work after the resources have been released. A generation guard keeps
        // a rapid restart on this same object from being cleared by stale cleanup.
        Task {
            // Bounded: a hung stopCapture would otherwise strand the whole
            // cleanup, leaking the compression session and the cached buffer.
            await self.stopCapture(streamToStop, label: "stop(gen \(stoppedGeneration))")

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                sampleHandlerQueue.async { continuation.resume() }
            }

            if let queueToDrain {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    queueToDrain.async { continuation.resume() }
                }
            }

            guard self.isStoppedGeneration(stoppedGeneration) else { return }
            self.clearStream(forGeneration: stoppedGeneration)

            self.encoder?.onEncodedPacket = nil
            self.encoder?.onEncodedFrame = nil
            self.encoder = nil
            self.encodeQueue = nil
            self.currentServer = nil
            self.stateLock.withLock { $0.lastPixelBuffer = nil }
            HDRConverter.releasePool()
            DitherPass.releaseBuffers()
            PatternInjector.releaseCachedPattern()
            debugLog("Capture resources released after stop")
        }
    }
}

// MARK: - StreamOutput

class StreamOutput: NSObject, SCStreamOutput {
    // Keep the closure out of the lock's generic state. Repeated lock reads
    // must copy a reference, not repeatedly reabstract the callback.
    private final class FrameHandler {
        let receive: (CMSampleBuffer) -> Void

        init(_ receive: @escaping (CMSampleBuffer) -> Void) {
            self.receive = receive
        }
    }

    private let handlerLock = OSAllocatedUnfairLock<FrameHandler?>(uncheckedState: nil)

    var onFrameReceived: ((CMSampleBuffer) -> Void)? {
        get { handlerLock.withLockUnchecked { $0 }?.receive }
        set {
            let handler = newValue.map(FrameHandler.init)
            handlerLock.withLockUnchecked { $0 = handler }
        }
    }

    /// ScreenCaptureKit hands out invalid sample buffers while a stream tears
    /// down, and non-screen output carries no pixels.
    static func shouldDeliver(type: SCStreamOutputType, sampleBuffer: CMSampleBuffer) -> Bool {
        type == .screen && sampleBuffer.isValid
    }

    func deliverFrame(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard Self.shouldDeliver(type: type, sampleBuffer: sampleBuffer) else { return }
        onFrameReceived?(sampleBuffer)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        deliverFrame(sampleBuffer, of: type)
    }
}
