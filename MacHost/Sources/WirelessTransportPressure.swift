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

    /// Generation of the transport that is live at this instant. Encode
    /// submission captures it so a later VideoToolbox callback can be ignored
    /// once `reset` or `retire` has moved on.
    static var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return state.generation
    }

    /// Start a new video transport generation and return its pressure token.
    /// Hold `lock` across the USB load-controller transition so a preempted
    /// USB reset cannot re-activate the controller after a newer wireless reset
    /// retired it. Lock hierarchy is strictly `WirelessTransportPressure.lock`
    /// -> `USBAdaptiveLoadController.lock`.
    @discardableResult
    static func reset(wireless: Bool) -> UInt64 {
        let configuredMaxFPS = wireless ? 60 : USBAdaptiveFramePacer.configuredMaxFPS()
        lock.lock()
        defer { lock.unlock() }
        state.generation &+= 1
        state.wireless = wireless
        state.ready = false
        state.sendsInFlight = 0
        state.bytesInFlight = 0
        state.pauseUntilNs = 0
        state.lastAvailableSendBuffer = nil
        state.usbSendStartTimesNs.removeAll(keepingCapacity: true)
        let generation = state.generation

        if wireless {
            USBAdaptiveLoadController.shared.retireCurrent()
        } else {
            USBAdaptiveLoadController.shared.reset(
                generation: generation,
                maxFPS: configuredMaxFPS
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
