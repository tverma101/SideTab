import Foundation

/// Periodic safety-keyframe policy. Explicit decoder/startup recovery always
/// forces an IDR immediately; this controls only the routine periodic fallback.
enum EncoderGOPPolicy {
    static func safetySeconds(
        isWireless: Bool,
        frameRate: Int,
        adaptiveUSBEnabled: Bool
    ) -> Int {
        if isWireless { return 5 }
        // Large periodic USB IDRs can briefly stall presentation even when
        // the sender is current. Spread them out at the default 60 Hz rate.
        if frameRate == 60 { return 3 }
        if adaptiveUSBEnabled && frameRate > 60 { return 5 }
        return 1
    }
}
