import Foundation

/// Periodic safety-keyframe policy. Explicit decoder/startup recovery always
/// forces an IDR immediately; this controls only the routine periodic fallback.
enum EncoderGOPPolicy {
    static func safetySeconds(
        isWireless: Bool,
        frameRate: Int,
        adaptiveUSBEnabled: Bool
    ) -> Int {
        // Both USB and wireless stream over lossless, ordered TCP, so reference
        // chains are never lost on the wire and explicit recovery paths
        // (connect, decoder reset, starvation, oversized frame) always force an
        // IDR immediately. Short periodic USB GOPs (1-5 s) emitted huge IDRs at
        // high USB bitrates that repeatedly exhausted tablet MediaCodec input
        // slots and caused 100-600 ms stall cascades. Use the same 30 s safety
        // fallback across both transports; SideScreen_exp_gop still overrides.
        _ = (isWireless, frameRate, adaptiveUSBEnabled)
        return 30
    }

    /// Floor for `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration`.
    ///
    /// The frame-count GOP alone would space IDRs correctly at the nominal
    /// frame rate, but sparse streams (a 1 FPS clean-screen keepalive, or
    /// low-rate adaptive USB) stretch one GOP over tens of seconds of wall
    /// time. Pairing a short duration limit with that frame count turns the
    /// duration into the binding constraint instead: at a 1 s duration every
    /// sparse keepalive becomes a multi-hundred-KB IDR burst. Holding the
    /// duration at >= 30 s keeps the frame-count GOP binding in all normal
    /// cases — the duration only acts as a sparse-frame backstop, well above
    /// the frame-count period at every supported frame rate. Explicit
    /// client/resync IDR recovery (startup, decoder reset, oversized-frame
    /// rejection) is unaffected: those force a keyframe directly, bypassing
    /// both periodic limits.
    static let minKeyFrameIntervalDurationSeconds: Double = 30

    /// Duration-limit value to program for a GOP of `gopFrames` at
    /// `frameRate`, floored at `minKeyFrameIntervalDurationSeconds` so a
    /// sparse stream cannot turn the duration limit into an IDR storm.
    static func keyFrameIntervalDurationSeconds(gopFrames: Int, frameRate: Int) -> Double {
        guard frameRate > 0, gopFrames > 0 else { return minKeyFrameIntervalDurationSeconds }
        return max(Double(gopFrames) / Double(frameRate), minKeyFrameIntervalDurationSeconds)
    }
}
