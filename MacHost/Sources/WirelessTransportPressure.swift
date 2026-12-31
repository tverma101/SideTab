import Foundation
import os

/// Crosses the Network.framework -> VideoToolbox boundary without dropping
/// already-encoded reference frames. StreamingServer records shallow local
/// send pressure and samples TCP send-queue occupancy; VideoEncoder consults
/// the Wi-Fi gate before submitting routine captures. Forced keyframes bypass it.
///
/// Despite the historical name, this type also owns the per-connection send
/// accounting used by USBAdaptiveLoadController. USB does NOT use the binary
/// pause gate below: it converts those same signals into 120 -> 90 -> 60 pacing.
enum WirelessTransportPressure {
    private struct State {
        var generation: UInt64 = 0
        var wireless = false
        /// True only for high-refresh (>60 Hz) USB sessions where
        /// `USBAdaptiveLoadController` is active. Keeping this mirror inside
        /// `stateLock` skips 3 redundant `USBAdaptiveLoadController` lock
        /// acquisitions per frame on 60 Hz USB and wireless streams.
        var usbAdaptiveActive = false
        var ready = false
        var sendsInFlight = 0
        var bytesInFlight = 0
        var pauseUntilNs: UInt64 = 0
        var lastAvailableSendBuffer: UInt32?
    }

    private static let stateLock = OSAllocatedUnfairLock(initialState: State())

    /// Generation of the transport that is live at this instant. Encode
    /// submission captures it so a later VideoToolbox callback can be ignored
    /// once `reset` or `retire` has moved on.
    static var currentGeneration: UInt64 {
        stateLock.withLock { $0.generation }
    }

    /// Start a new video transport generation and return its pressure token.
    /// Hold the lock across the USB load-controller transition so a preempted
    /// USB reset cannot re-activate the controller after a newer wireless reset
    /// retired it. Lock hierarchy is strictly `stateLock`
    /// -> `USBAdaptiveLoadController.lock`.
    @discardableResult
    static func reset(wireless: Bool) -> UInt64 {
        let configuredMaxFPS = wireless ? 60 : USBAdaptiveFramePacer.configuredMaxFPS()
        return stateLock.withLock { state -> UInt64 in
            state.generation &+= 1
            state.wireless = wireless
            state.ready = false
            state.sendsInFlight = 0
            state.bytesInFlight = 0
            state.pauseUntilNs = 0
            state.lastAvailableSendBuffer = nil
            let generation = state.generation

            if wireless {
                state.usbAdaptiveActive = false
                USBAdaptiveLoadController.shared.retireCurrent()
            } else {
                let effectiveMaxFPS = USBAdaptiveLoadController.shared.reset(
                    generation: generation,
                    maxFPS: configuredMaxFPS
                )
                state.usbAdaptiveActive = effectiveMaxFPS > 60
            }
            return generation
        }
    }

    /// Keep the USB adaptive mirror aligned when a live session's source
    /// ceiling changes mid-stream. Called outside `USBAdaptiveLoadController`'s
    /// lock so the lock order never inverts.
    static func setUSBAdaptiveActive(generation: UInt64, active: Bool) {
        stateLock.withLock { state in
            guard state.generation == generation, !state.wireless else { return }
            state.usbAdaptiveActive = active
        }
    }

    /// Whether per-frame TCP send-buffer sampling has an active consumer for
    /// `generation` (wireless congestion gate or >60 Hz adaptive USB). 60 Hz
    /// USB has neither, so `StreamingServer` can skip both the metadata read
    /// and the `observeSendBuffer` lock on every frame.
    static func needsSendBufferSampling(generation: UInt64) -> Bool {
        stateLock.withLock { state in
            guard state.generation == generation, state.ready else { return false }
            return state.wireless || state.usbAdaptiveActive
        }
    }

    static func setReady(generation: UInt64) {
        stateLock.withLock { state in
            guard state.generation == generation else { return }
            state.ready = true
        }
    }

    static func beginSend(
        generation: UInt64,
        bytes: Int = 0,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let usbCount: Int? = stateLock.withLock { state -> Int? in
            guard state.generation == generation, state.ready else { return nil }
            state.sendsInFlight += 1
            state.bytesInFlight += max(0, bytes)
            return state.usbAdaptiveActive ? state.sendsInFlight : nil
        }

        if let usbCount {
            USBAdaptiveLoadController.shared.observeSendsInFlight(
                generation: generation,
                count: usbCount,
                nowNs: nowNs
            )
        }
    }

    /// Retire one send. The caller passes the start timestamp it captured
    /// when the send began, so the USB duration is measured for that exact
    /// send — no shared FIFO queue to pair completions against, and no
    /// O(n) `removeFirst()` memmove per completion. Completions are not
    /// guaranteed to run in submission order, so FIFO pairing could charge
    /// one send's latency to another; the captured timestamp cannot drift.
    static func completeSend(
        generation: UInt64,
        bytes: Int = 0,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        sendStartedNs: UInt64
    ) {
        let usbObservation: (durationNs: UInt64, sendsInFlightAfter: Int)? = stateLock.withLock { state -> (UInt64, Int)? in
            guard state.generation == generation else { return nil }
            state.sendsInFlight = max(0, state.sendsInFlight - 1)
            state.bytesInFlight = max(0, state.bytesInFlight - max(0, bytes))
            guard state.usbAdaptiveActive else { return nil }
            let durationNs = nowNs >= sendStartedNs ? nowNs - sendStartedNs : 0
            return (durationNs, state.sendsInFlight)
        }

        if let usbObservation {
            USBAdaptiveLoadController.shared.observeSendCompletion(
                generation: generation,
                durationNs: usbObservation.durationNs,
                sendsInFlightAfter: usbObservation.sendsInFlightAfter,
                nowNs: nowNs
            )
        }
    }

    /// Sample TCP send-queue occupancy before submitting an encoded frame.
    ///
    /// Apple's `nw_tcp_get_available_send_buffer` / `NWProtocolTCP.Metadata.availableSendBuffer`
    /// reports bytes currently queued waiting to be acknowledged (0 when the
    /// socket is drained), not free buffer space. Pause routine Wi-Fi encodes
    /// briefly when the queued backlog exceeds one frame plus the queue allowance.
    /// USB forwards the sample to its adaptive load controller instead.
    static func observeSendBuffer(
        generation: UInt64,
        availableBytes: UInt32,
        frameBytes: Int,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let forwardToUSBLoadController: Bool = stateLock.withLock { state -> Bool in
            guard state.generation == generation, state.ready else { return false }
            state.lastAvailableSendBuffer = availableBytes
            guard !state.wireless else {
                let queuedBytes = Int64(availableBytes)
                let allowance = Int64(max(0, frameBytes)) + Int64(WirelessFreshnessPolicy.maxQueuedBacklogBytes)
                if queuedBytes > allowance {
                    let deadline = nowNs &+ WirelessFreshnessPolicy.sendBufferPauseNs
                    if deadline > state.pauseUntilNs {
                        state.pauseUntilNs = deadline
                    }
                } else {
                    // Fresh evidence that the TCP queue drained releases an older hold immediately.
                    state.pauseUntilNs = 0
                }
                return false
            }
            return state.usbAdaptiveActive
        }

        if forwardToUSBLoadController {
            USBAdaptiveLoadController.shared.observeSendBuffer(
                generation: generation,
                availableBytes: availableBytes,
                frameBytes: frameBytes,
                nowNs: nowNs
            )
        }
    }

    static func retire(generation: UInt64) {
        let retireUSB: Bool = stateLock.withLock { state -> Bool in
            guard state.generation == generation else { return false }
            let retireUSB = !state.wireless
            state.generation &+= 1
            state.ready = false
            state.sendsInFlight = 0
            state.bytesInFlight = 0
            state.pauseUntilNs = 0
            state.lastAvailableSendBuffer = nil
            state.wireless = false
            state.usbAdaptiveActive = false
            return retireUSB
        }

        if retireUSB {
            USBAdaptiveLoadController.shared.retire(generation: generation)
        }
    }

    /// Routine captures are suppressed only before VideoToolbox sees them on
    /// Wi-Fi. This keeps H.264/HEVC reference chains valid while preventing
    /// routine encode work from outrunning either local Network.framework
    /// submission or the TCP sender buffer during a transient Wi-Fi slowdown.
    /// USB pressure is handled by USBAdaptiveLoadController instead.
    static var shouldPauseEncoding: Bool {
        shouldPauseEncoding(at: DispatchTime.now().uptimeNanoseconds)
    }

    static func shouldPauseEncoding(at nowNs: UInt64) -> Bool {
        stateLock.withLock { state in
            guard state.wireless, state.ready else { return false }
            return state.sendsInFlight >= WirelessFreshnessPolicy.maxSenderInFlightFrames ||
                state.bytesInFlight >= WirelessFreshnessPolicy.maxSenderInFlightBytes ||
                nowNs < state.pauseUntilNs
        }
    }

    /// Lightweight live diagnostics for separating socket pressure from
    /// encoder/capture pressure. The values are sampled under the same lock as
    /// the admission decision, so the log cannot describe a different
    /// transport generation.
    static func diagnosticSnapshot() -> (
        sendsInFlight: Int,
        bytesInFlight: Int,
        pauseUntilNs: UInt64,
        availableSendBuffer: UInt32?
    ) {
        stateLock.withLock { state in
            (
                state.sendsInFlight,
                state.bytesInFlight,
                state.pauseUntilNs,
                state.lastAvailableSendBuffer
            )
        }
    }

    // Test visibility without exposing mutable state to production callers.
    static func snapshotForTest() -> (
        generation: UInt64,
        wireless: Bool,
        ready: Bool,
        sendsInFlight: Int,
        bytesInFlight: Int,
        pauseUntilNs: UInt64,
        availableSendBuffer: UInt32?
    ) {
        stateLock.withLock { state in
            (
                state.generation,
                state.wireless,
                state.ready,
                state.sendsInFlight,
                state.bytesInFlight,
                state.pauseUntilNs,
                state.lastAvailableSendBuffer
            )
        }
    }
}
