import Foundation

/// Resolves the VideoToolbox rate-control target for one encode session.
///
/// The quality preset sets a minimum floor, and a user-selected USB bitrate
/// above that preset is honored instead of silently falling back to the preset.
/// Wireless always follows the quality preset bounded by the LAN session cap
/// so a high USB bitrate cannot flood Wi-Fi. Values outside VideoToolbox's
/// representable range are clamped and reported via `clampedInput`.
enum EncoderRateControlPolicy {
    enum Source: String, Equatable {
        /// `SideScreen_exp_bitrate` debug override.
        case experimental
        /// Gaming Boost pins the bounded ultralow profile.
        case gamingBoost
        /// Wireless follows the quality preset under the LAN cap.
        case wirelessPreset
        /// User's USB bitrate exceeds the quality preset and wins.
        case userBitrate
        /// Quality preset is the highest applicable input.
        case qualityPreset
    }

    struct Request: Equatable {
        let qualityPresetMbps: Int
        let uiBitrateMbps: Int
        let gamingBoost: Bool
        let isWireless: Bool
        let experimentalBitrateMbps: Int?
        let sessionCapMbps: Int?
        let frameRate: Int

        init(
            qualityPresetMbps: Int,
            uiBitrateMbps: Int,
            gamingBoost: Bool,
            isWireless: Bool,
            experimentalBitrateMbps: Int?,
            sessionCapMbps: Int?,
            frameRate: Int = 60
        ) {
            self.qualityPresetMbps = qualityPresetMbps
            self.uiBitrateMbps = uiBitrateMbps
            self.gamingBoost = gamingBoost
            self.isWireless = isWireless
            self.experimentalBitrateMbps = experimentalBitrateMbps
            self.sessionCapMbps = sessionCapMbps
            self.frameRate = frameRate
        }
    }

    struct Resolution: Equatable {
        let targetMbps: Int
        /// 1-second `DataRateLimits` ceiling (1.5x target, bounded by peak ceiling).
        let peakMbps: Int
        let source: Source
        let clampedInput: Bool
    }

    /// `kVTCompressionPropertyKey_AverageBitRate` is a `CFNumber<SInt32>`:
    /// values above `Int32.max` bits/sec (~2147 Mbps) fail silently and `<= 0`
    /// drops rate control entirely.
    static let floorMbps = 1
    static let ceilingMbps = 2_000
    /// 120 Hz at 2800×1752 holds steadily near ~75 Mbps average; a higher
    /// default USB target (such as 1000 Mbps) queues VideoToolbox past one
    /// frame interval and triggers an immediate downshift off 120 Hz.
    static let highRefreshUSBCeilingMbps = 80

    static func resolve(_ request: Request) -> Resolution {
        var clamped = false

        func clamp(_ value: Int?) -> Int? {
            guard let value else { return nil }
            let bounded = min(max(value, floorMbps), ceilingMbps)
            if bounded != value { clamped = true }
            return bounded
        }

        let preset = clamp(request.qualityPresetMbps) ?? floorMbps
        let ui = clamp(request.uiBitrateMbps)
        // Treat <= 0 experimental overrides as unset rather than clamping to 1 Mbps.
        let validExperimental = request.experimentalBitrateMbps.flatMap { $0 > 0 ? $0 : nil }
        let experimental = clamp(validExperimental)
        let sessionCap = clamp(request.sessionCapMbps)

        let requested: Int
        let source: Source
        if request.isWireless {
            // On Wi-Fi the chosen quality preset is an upper bound: a stale
            // SideScreen_exp_bitrate override may only lower it, never inflate
            // ultralow (6 Mbps) up to the 40 Mbps wireless ceiling.
            if let experimental, experimental < preset {
                requested = experimental
                source = .experimental
            } else if request.gamingBoost {
                requested = preset
                source = .gamingBoost
            } else {
                requested = preset
                source = .wirelessPreset
            }
        } else if let experimental {
            requested = experimental
            source = .experimental
        } else if request.gamingBoost {
            requested = preset
            source = .gamingBoost
        } else if let ui, ui > preset {
            requested = ui
            source = .userBitrate
        } else {
            requested = preset
            source = .qualityPreset
        }

        let capped = sessionCap.map { min(requested, $0) } ?? requested
        var target = min(max(capped, floorMbps), ceilingMbps)
        if !request.isWireless && !request.gamingBoost && request.frameRate > 60 {
            target = min(target, highRefreshUSBCeilingMbps)
        }

        let requestedPeak = target + target / 2
        let peakCeiling = request.isWireless
            ? WirelessFreshnessPolicy.peakBitrateMbps
            : sessionCap.map { $0 + $0 / 2 } ?? Int.max
        let peak = min(requestedPeak, peakCeiling)

        return Resolution(
            targetMbps: target,
            peakMbps: max(peak, target),
            source: source,
            clampedInput: clamped
        )
    }
}
