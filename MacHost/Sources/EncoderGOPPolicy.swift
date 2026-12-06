import Foundation

/// Periodic safety-keyframe policy. Explicit decoder/startup recovery always
/// forces an IDR immediately; this controls only the routine periodic fallback.
enum EncoderGOPPolicy {
    static func safetySeconds(
        isWireless: Bool,
        frameRate: Int,
        adaptiveUSBEnabled: Bool
    ) -> Int {
        // TCP preserves the reference chain; a long fallback interval avoids
        // large IDR bursts during motion while recovery paths still force an IDR.
        if isWireless { return 30 }
        // Large periodic USB keyframes can briefly stall the tablet decoder.
        if frameRate == 60 { return 3 }
        if adaptiveUSBEnabled && frameRate > 60 { return 5 }
        return 1
    }
}
