import Foundation
import os

/// Motion-side adaptive FPS controller for high-refresh USB sessions.
///
/// Primary pressure signals:
///   - multiple Network.framework sends still outstanding before `contentProcessed`
///   - `contentProcessed` taking multiple target-frame intervals
///   - repeated decoder recovery/keyframe pulses in a short window
///   - capture-to-encoder-output age staying over several target-frame periods
/// Corroborating signal:
///   - TCP send-buffer headroom becoming critically small
///
/// Network.framework can accept a message larger than the currently available
/// kernel send buffer, so frameBytes > availableSendBuffer is NOT by itself
/// evidence of congestion. Apple recommends `contentProcessed` as the live-data
/// pacing point; this controller therefore gives completion timing/backlog more
/// weight than instantaneous send-buffer capacity.
///
/// Host encode-age strikes are tracked separately from transport mild-pressure
/// strikes. A fast network completion must not erase evidence that VideoToolbox
/// itself is falling behind. Conversely, one slow encode followed by a healthy
/// encode resets the encode-age streak so distant outliers do not accumulate.
///
/// A single recovery pulse is expected during startup, reconnect, or a decoder
/// reset. MediaCodec starvation, however, produces repeated forced-IDR requests
/// (the Android client throttles forced requests to 200 ms). Three pulses inside
/// one second are therefore treated as strong downstream decoder pressure.
///
/// Explicit recovery also creates an unusually large IDR. A short grace window
/// ignores transport/encode pressure caused by that IDR itself, preventing a
/// normal startup/recovery burst from teaching the controller that 120 FPS is
/// unstable. Recovery-burst pressure is never suppressed by this grace window.
///
/// The policy is intentionally asymmetric: congestion falls back quickly,
/// while recovery is slower and requires healthy completions. That hysteresis
/// prevents a marginal 120-Hz path from bouncing 120 <-> 90 every few frames.
///
/// The transport generation is supplied by WirelessTransportPressure (despite
/// that historical type name it owns both USB and Wi-Fi send accounting). Old
/// callbacks from a replaced connection therefore cannot perturb a new USB
/// session.
final class USBAdaptiveLoadController {
    enum PressureKind: String, Equatable {
        case sendBacklog
        case sendBuffer
        case slowSend
        case encodeAge
        case recoveryBurst
    }

    enum Severity {
        case mild
        case severe
    }

    struct Snapshot: Equatable {
        let generation: UInt64
        let active: Bool
        let maxFPS: Int
        let targetFPS: Int
        let mildPressureStrikes: Int
        let encodeAgeStrikes: Int
        let healthyCompletions: Int
        let rampPenalty: Int
        let lastPressureNs: UInt64
        let recoveryPulseCount: Int
        let transportGraceUntilNs: UInt64
        /// Memoized FPS ladder for `maxFPS`. Exposed so tests can prove the
        /// ladder is cached in `State` instead of rebuilt per frame.
        let fpsLevels: [Int]
    }

    static let shared = USBAdaptiveLoadController()

    private struct State {
        var generation: UInt64 = 0
        var active = false
        var maxFPS = 60
        var targetFPS = 60
        /// Sorted FPS ladder for `maxFPS`, memoized at reset / ceiling change
        /// so per-frame downshift/ramp checks never allocate a Set or re-sort.
        var levels: [Int] = [60]
        var mildPressureStrikes = 0
        var encodeAgeStrikes = 0
        var healthyCompletions = 0
        var rampPenalty = 0
        var lastPressureNs: UInt64 = 0
        var lastAdjustmentNs: UInt64 = 0
        var lastRampUpNs: UInt64 = 0
        var hasAdjusted = false
        var recoveryPulseCount = 0
        var lastRecoveryPulseNs: UInt64 = 0
        var transportGraceUntilNs: UInt64 = 0
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    private static let downshiftCooldownNs: UInt64 = 250_000_000
    private static let postRampPenaltyWindowNs: UInt64 = 2_000_000_000
    private static let healthyCompletionsForRamp = 12
    private static let mildStrikesForDownshift = 2
    private static let encodeAgeStrikesForDownshift = 2
    private static let maxRampPenalty = 3
    private static let recoveryBurstWindowNs: UInt64 = 1_000_000_000
    private static let recoveryPulsesForDownshift = 3
    private static let keyframeTransportGraceNs: UInt64 = 250_000_000
    private static let minimumEncodeAgePressureNs: UInt64 = 25_000_000
    /// Corroborating TCP send-queue threshold. `NWProtocolTCP.Metadata.availableSendBuffer`
    /// reports bytes currently queued waiting for ACK (0 on a drained loopback
    /// socket). Only flag congestion when queued unacknowledged bytes exceed one
    /// frame plus this backlog allowance.
    private static let highSendQueueBacklogBytes = 256 * 1024

    @discardableResult
    func reset(generation: UInt64, maxFPS rawMaxFPS: Int) -> Int {
        let maxFPS = Self.clampFPS(rawMaxFPS)
        stateLock.withLock { state in
            state = State(
                generation: generation,
                active: maxFPS > 60,
                maxFPS: maxFPS,
                targetFPS: maxFPS,
                levels: Self.levels(maxFPS: maxFPS)
            )
        }
        return maxFPS
    }

    func retire(generation: UInt64) {
        stateLock.withLock { state in
            if state.generation == generation {
                state = State()
            }
        }
    }

    /// Retire whichever USB generation is active. Used when the single video
    /// transport switches to Wi-Fi.
    func retireCurrent() {
        stateLock.withLock { state in
            state = State()
        }
    }

    /// Current motion target, with a possible cautious ramp-up when the path has
    /// remained healthy long enough. Call from the frame pacer on changed frames.
    func motionTargetFPS(
        maxFPS rawMaxFPS: Int,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Int {
        let requestedMax = Self.clampFPS(rawMaxFPS)
        let (targetFPS, ceilingChange): (Int, (generation: UInt64, active: Bool)?) = stateLock.withLock { state in
            guard state.generation != 0 else { return (requestedMax, nil) }

            var changed: (UInt64, Bool)?
            // Settings can change while the USB connection stays alive. Starting a
            // fresh ladder at the newly requested ceiling is safer than carrying a
            // 60/90 decision that was learned for a different source cadence.
            if state.maxFPS != requestedMax {
                let generation = state.generation
                let active = requestedMax > 60
                state = State(
                    generation: generation,
                    active: active,
                    maxFPS: requestedMax,
                    targetFPS: requestedMax,
                    levels: Self.levels(maxFPS: requestedMax)
                )
                changed = (generation, active)
                debugLog("USB adaptive FPS: source ceiling changed -> \(requestedMax), controller reset")
            }

            guard state.active else { return (requestedMax, changed) }
            Self.maybeRampUp(&state, nowNs: nowNs)
            return (state.targetFPS, changed)
        }

        if let ceilingChange {
            WirelessTransportPressure.setUSBAdaptiveActive(
                generation: ceilingChange.generation,
                active: ceilingChange.active
            )
        }
        return targetFPS
    }

    func observeSendsInFlight(
        generation: UInt64,
        count: Int,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard count >= 2 else { return }
        recordPressure(
            generation: generation,
            kind: .sendBacklog,
            severity: count >= 3 ? .severe : .mild,
            nowNs: nowNs
        )
    }

    func observeSendBuffer(
        generation: UInt64,
        availableBytes: UInt32,
        frameBytes: Int,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let queuedBytes = Int64(availableBytes)
        let allowance = Int64(max(0, frameBytes)) + Int64(Self.highSendQueueBacklogBytes)
        guard queuedBytes > allowance else { return }
        // Send-queue backlog is corroboration, never a one-sample hard downshift.
        // Healthy contentProcessed completions decay this transport strike again.
        recordPressure(
            generation: generation,
            kind: .sendBuffer,
            severity: .mild,
            nowNs: nowNs
        )
    }

    /// Feed capture -> VideoToolbox output age into an independent strike streak.
    /// The callback can be asynchronous, so rising age is direct evidence that
    /// work is spending multiple frame periods inside the host capture/encode
    /// pipeline even when TCP itself is draining normally. Two consecutive
    /// over-budget encoded frames are required before a one-tier downshift.
    ///
    /// `generation` is the transport generation captured when the frame was
    /// submitted. A callback from a connection that has already been replaced
    /// must not strike, or downshift, the session that is live now.
    func observeEncodedFrameAge(
        generation: UInt64,
        ageNs: UInt64,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let shouldDownshift = stateLock.withLock { state -> Bool in
            guard state.active, state.generation == generation else {
                return false
            }

            // Recovery IDRs are intentionally large; do not learn host overload from
            // their encode age. Also clear the streak so pre-IDR evidence cannot join
            // with a later unrelated sample after the grace window.
            if nowNs < state.transportGraceUntilNs {
                state.encodeAgeStrikes = 0
                return false
            }

            let intervalNs = Self.intervalNs(fps: state.targetFPS)
            let thresholdNs = max(Self.minimumEncodeAgePressureNs, intervalNs &* 3)
            guard ageNs > thresholdNs else {
                state.encodeAgeStrikes = 0
                return false
            }

            state.encodeAgeStrikes = min(
                Self.encodeAgeStrikesForDownshift,
                state.encodeAgeStrikes + 1
            )
            if state.encodeAgeStrikes >= Self.encodeAgeStrikesForDownshift {
                state.encodeAgeStrikes = 0
                return true
            }
            return false
        }

        if shouldDownshift {
            recordPressure(
                generation: generation,
                kind: .encodeAge,
                severity: .severe,
                nowNs: nowNs
            )
        }
    }

    /// Observe a host keyframe/recovery pulse. One or two pulses can be normal
    /// startup/reset traffic. Three pulses inside the burst window are a strong
    /// signal that the client is repeatedly losing decoder continuity or input
    /// buffers, so step down one motion tier. The burst counter resets after a
    /// downshift so sustained trouble must provide fresh evidence for 90 -> 60.
    func observeRecoveryPulse(
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let downshiftGeneration = stateLock.withLock { state -> UInt64? in
            guard state.active, state.generation != 0 else {
                return nil
            }

            // A forced IDR is much larger than a routine P-frame. Ignore transport
            // or encode-age pressure caused by that intentional burst for a bounded
            // interval. A repeated recovery burst still downshifts below.
            let graceDeadline = nowNs &+ Self.keyframeTransportGraceNs
            if graceDeadline > state.transportGraceUntilNs {
                state.transportGraceUntilNs = graceDeadline
            }
            state.encodeAgeStrikes = 0

            if state.lastRecoveryPulseNs == 0 ||
                Self.elapsed(from: state.lastRecoveryPulseNs, to: nowNs) > Self.recoveryBurstWindowNs {
                state.recoveryPulseCount = 1
            } else {
                state.recoveryPulseCount = min(
                    Self.recoveryPulsesForDownshift,
                    state.recoveryPulseCount + 1
                )
            }
            state.lastRecoveryPulseNs = nowNs

            if state.recoveryPulseCount >= Self.recoveryPulsesForDownshift {
                state.recoveryPulseCount = 0
                return state.generation
            }
            return nil
        }

        if let generation = downshiftGeneration {
            recordPressure(
                generation: generation,
                kind: .recoveryBurst,
                severity: .severe,
                nowNs: nowNs
            )
        }
    }

    /// `durationNs` is beginSend -> Network.framework `contentProcessed`.
    /// Apple defines that completion as the point where the stack consumed the
    /// data, so a duration several target-frame intervals long means the
    /// producer is outrunning local transport submission even on ADB loopback.
    func observeSendCompletion(
        generation: UInt64,
        durationNs: UInt64,
        sendsInFlightAfter: Int,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let isSlow = stateLock.withLock { state -> Bool in
            guard state.active, state.generation == generation else {
                return false
            }

            let intervalNs = Self.intervalNs(fps: state.targetFPS)
            let slowThresholdNs = max(20_000_000, intervalNs &* 2)
            let healthyThresholdNs = intervalNs + intervalNs / 2
            let isSlow = durationNs > slowThresholdNs
            let isHealthy = !isSlow && sendsInFlightAfter == 0 && durationNs <= healthyThresholdNs

            if isHealthy {
                state.healthyCompletions = min(state.healthyCompletions + 1, 10_000)
                // Network health only decays network-derived mild pressure. It must
                // not erase a VideoToolbox encode-age streak.
                if state.mildPressureStrikes > 0 {
                    state.mildPressureStrikes -= 1
                }
                return false
            }
            return isSlow
        }

        if isSlow {
            recordPressure(
                generation: generation,
                kind: .slowSend,
                severity: sendsInFlightAfter >= 2 ? .severe : .mild,
                nowNs: nowNs
            )
        }
    }

    func snapshotForTest() -> Snapshot {
        stateLock.withLock { state in
            Snapshot(
                generation: state.generation,
                active: state.active,
                maxFPS: state.maxFPS,
                targetFPS: state.targetFPS,
                mildPressureStrikes: state.mildPressureStrikes,
                encodeAgeStrikes: state.encodeAgeStrikes,
                healthyCompletions: state.healthyCompletions,
                rampPenalty: state.rampPenalty,
                lastPressureNs: state.lastPressureNs,
                recoveryPulseCount: state.recoveryPulseCount,
                transportGraceUntilNs: state.transportGraceUntilNs,
                fpsLevels: state.levels
            )
        }
    }

    private func recordPressure(
        generation: UInt64,
        kind: PressureKind,
        severity: Severity,
        nowNs: UInt64
    ) {
        stateLock.withLock { state in
            guard state.active, state.generation == generation else { return }

            // A large forced IDR can transiently look like network or encode
            // congestion. Do not let that expected burst alter the motion tier.
            // Decoder-recovery bursts are a separate signal and bypass this guard.
            if kind != .recoveryBurst && nowNs < state.transportGraceUntilNs {
                return
            }

            // At the lowest tier a downshift is impossible. Letting pressure
            // samples reset the healthy-completion/ramp clock here pinned the
            // controller at 60 FPS forever: every sample wiped the evidence the
            // upward probe needs, and no step-down was ever logged. The
            // adjustment cooldown and healthy-completion requirement still gate
            // the upward probe, and a failed probe at the next tier re-applies
            // pressure with a ramp penalty.
            guard let tier = state.levels.firstIndex(of: state.targetFPS), tier > 0 else {
                return
            }

            state.lastPressureNs = nowNs
            state.healthyCompletions = 0

            if state.lastRampUpNs > 0,
               Self.elapsed(from: state.lastRampUpNs, to: nowNs) < Self.postRampPenaltyWindowNs {
                state.rampPenalty = min(Self.maxRampPenalty, state.rampPenalty + 1)
                state.lastRampUpNs = 0 // one penalty per failed ramp attempt
            }

            switch severity {
            case .severe:
                state.mildPressureStrikes = 0
                state.encodeAgeStrikes = 0
                Self.stepDownIfAllowed(&state, kind: kind, nowNs: nowNs)
            case .mild:
                state.mildPressureStrikes = min(
                    Self.mildStrikesForDownshift,
                    state.mildPressureStrikes + 1
                )
                if state.mildPressureStrikes >= Self.mildStrikesForDownshift {
                    if Self.stepDownIfAllowed(&state, kind: kind, nowNs: nowNs) {
                        state.mildPressureStrikes = 0
                        state.encodeAgeStrikes = 0
                    }
                }
            }
        }
    }

    @discardableResult
    private static func stepDownIfAllowed(_ state: inout State, kind: PressureKind, nowNs: UInt64) -> Bool {
        let levels = state.levels
        guard let index = levels.firstIndex(of: state.targetFPS), index > 0 else {
            return false
        }

        if state.hasAdjusted,
           Self.elapsed(from: state.lastAdjustmentNs, to: nowNs) < Self.downshiftCooldownNs {
            return false
        }

        let old = state.targetFPS
        state.targetFPS = levels[index - 1]
        state.lastAdjustmentNs = nowNs
        state.hasAdjusted = true
        state.mildPressureStrikes = 0
        state.encodeAgeStrikes = 0
        debugLog("USB adaptive FPS: \(old) -> \(state.targetFPS) (pressure=\(kind.rawValue), penalty=\(state.rampPenalty))")
        return true
    }

    private static func maybeRampUp(_ state: inout State, nowNs: UInt64) {
        let levels = state.levels
        guard let index = levels.firstIndex(of: state.targetFPS), index + 1 < levels.count else {
            // A long stable run at the ceiling forgives one prior failed probe.
            if state.rampPenalty > 0,
               state.lastPressureNs > 0,
               Self.elapsed(from: state.lastPressureNs, to: nowNs) >= 20_000_000_000 {
                state.rampPenalty -= 1
                state.lastPressureNs = nowNs
            }
            return
        }
        guard state.healthyCompletions >= Self.healthyCompletionsForRamp else { return }

        let baseDelayNs: UInt64 = state.targetFPS <= 60
            ? 2_000_000_000
            : 5_000_000_000
        let multiplier = UInt64(1 << min(Self.maxRampPenalty, state.rampPenalty))
        let requiredDelay = baseDelayNs &* multiplier
        let sincePressure = state.lastPressureNs == 0
            ? UInt64.max
            : Self.elapsed(from: state.lastPressureNs, to: nowNs)
        let sinceAdjustment = state.hasAdjusted
            ? Self.elapsed(from: state.lastAdjustmentNs, to: nowNs)
            : UInt64.max
        guard sincePressure >= requiredDelay, sinceAdjustment >= requiredDelay else { return }

        let old = state.targetFPS
        state.targetFPS = levels[index + 1]
        state.lastAdjustmentNs = nowNs
        state.lastRampUpNs = nowNs
        state.hasAdjusted = true
        state.healthyCompletions = 0
        state.mildPressureStrikes = 0
        state.encodeAgeStrikes = 0
        debugLog("USB adaptive FPS: \(old) -> \(state.targetFPS) (healthy ramp, penalty=\(state.rampPenalty))")
    }

    private static func levels(maxFPS: Int) -> [Int] {
        Array(Set([min(60, maxFPS), min(90, maxFPS), maxFPS])).sorted()
    }

    private static func clampFPS(_ fps: Int) -> Int {
        min(max(fps, 1), 240)
    }

    private static func intervalNs(fps: Int) -> UInt64 {
        UInt64(1_000_000_000 / max(1, fps))
    }

    private static func elapsed(from earlier: UInt64, to later: UInt64) -> UInt64 {
        guard later >= earlier else { return 0 }
        return later - earlier
    }
}
