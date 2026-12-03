import Foundation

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
        var ready = false
        var sendsInFlight = 0
        var bytesInFlight = 0
        var pauseUntilNs: UInt64 = 0
        var lastAvailableSendBuffer: UInt32?
        var usbSendStartTimesNs: [UInt64] = []
    }

    private static let lock = NSLock()
    private static var state = State()

    /// Start a new video transport generation and return its pressure token.
    @discardableResult
    static func reset(wireless: Bool) -> UInt64 {
        lock.lock()
        state.generation &+= 1
        state.wireless = wireless
        state.ready = false
        state.sendsInFlight = 0
        state.bytesInFlight = 0
        state.pauseUntilNs = 0
        state.lastAvailableSendBuffer = nil
        state.usbSendStartTimesNs.removeAll(keepingCapacity: true)
        let generation = state.generation
        lock.unlock()

        if wireless {
            USBAdaptiveLoadController.shared.retireCurrent()
        } else {
            USBAdaptiveLoadController.shared.reset(
                generation: generation,
                maxFPS: USBAdaptiveFramePacer.configuredMaxFPS()
            )
        }
        return generation
    }

    static func setReady(generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard state.generation == generation else { return }
        state.ready = true
    }

    static func beginSend(
        generation: UInt64,
        bytes: Int = 0,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        var usbCount: Int?
        lock.lock()
        if state.generation == generation, state.ready {
            state.sendsInFlight += 1
            state.bytesInFlight += max(0, bytes)
            if !state.wireless {
                state.usbSendStartTimesNs.append(nowNs)
                usbCount = state.sendsInFlight
            }
        }
        lock.unlock()

        if let usbCount {
            USBAdaptiveLoadController.shared.observeSendsInFlight(
                generation: generation,
                count: usbCount,
                nowNs: nowNs
            )
        }
    }

    static func completeSend(
        generation: UInt64,
        bytes: Int = 0,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        var usbDurationNs: UInt64?
        var usbInFlightAfter = 0

        lock.lock()
        guard state.generation == generation else {
            lock.unlock()
            return
        }
        state.sendsInFlight = max(0, state.sendsInFlight - 1)
        state.bytesInFlight = max(0, state.bytesInFlight - max(0, bytes))
        if !state.wireless {
            if !state.usbSendStartTimesNs.isEmpty {
                let start = state.usbSendStartTimesNs.removeFirst()
                usbDurationNs = nowNs >= start ? nowNs - start : 0
            }
            usbInFlightAfter = state.sendsInFlight
        }
        lock.unlock()

        if let usbDurationNs {
            USBAdaptiveLoadController.shared.observeSendCompletion(
                generation: generation,
                durationNs: usbDurationNs,
                sendsInFlightAfter: usbInFlightAfter,
                nowNs: nowNs
            )
        }
    }

    /// The measured Wi-Fi signal is pending TCP bytes. Pause briefly when
    /// the backlog exceeds one frame plus the queue allowance. USB still
    /// forwards the raw sample to its own adaptive controller.
    static func observeSendBuffer(
        generation: UInt64,
        availableBytes: UInt32,
        frameBytes: Int,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        lock.lock()
        guard state.generation == generation, state.ready else {
            lock.unlock()
            return
        }

        state.lastAvailableSendBuffer = availableBytes
        guard state.wireless else {
            lock.unlock()
            USBAdaptiveLoadController.shared.observeSendBuffer(
                generation: generation,
                availableBytes: availableBytes,
                frameBytes: frameBytes,
                nowNs: nowNs
            )
            return
        }
        defer { lock.unlock() }

        if Int(availableBytes) - frameBytes > WirelessFreshnessPolicy.maxQueuedBacklogBytes {
            let deadline = nowNs &+ WirelessFreshnessPolicy.sendBufferPauseNs
            if deadline > state.pauseUntilNs {
                state.pauseUntilNs = deadline
            }
        } else {
            // Fresh evidence that the TCP queue has room should release an older
            // buffer-pressure hold immediately. Local sends-in-flight pressure is
            // still evaluated independently below.
            state.pauseUntilNs = 0
        }
    }

    static func retire(generation: UInt64) {
        lock.lock()
        guard state.generation == generation else {
            lock.unlock()
            return
        }
        let retireUSB = !state.wireless
        state.generation &+= 1
        state.ready = false
        state.sendsInFlight = 0
        state.bytesInFlight = 0
        state.pauseUntilNs = 0
        state.lastAvailableSendBuffer = nil
        state.usbSendStartTimesNs.removeAll(keepingCapacity: true)
        state.wireless = false
        lock.unlock()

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
        lock.lock()
        defer { lock.unlock() }
        guard state.wireless, state.ready else { return false }
        return state.sendsInFlight >= WirelessFreshnessPolicy.maxSenderInFlightFrames ||
            state.bytesInFlight >= WirelessFreshnessPolicy.maxSenderInFlightBytes ||
            nowNs < state.pauseUntilNs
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
        lock.lock()
        defer { lock.unlock() }
        return (
            state.sendsInFlight,
            state.bytesInFlight,
            state.pauseUntilNs,
            state.lastAvailableSendBuffer
        )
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
        lock.lock()
        defer { lock.unlock() }
        return (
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
