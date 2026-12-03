import Foundation

/// Debounce for physical USB cable presence. `adb reverse` can keep a loopback
/// video socket half-open after the cable disappears, so transport callbacks
/// alone cannot prove that the tablet is still attached.
enum USBPhysicalPresenceSample {
    case present
    case absent
    /// adb missing, unauthorized/offline-only, or the adb server did not
    /// answer. Mac-side probe failures must neither kill a healthy stream nor
    /// clear already observed evidence of removal.
    case inconclusive
}

struct USBPhysicalPresencePolicy {
    static let requiredConsecutiveAbsences = 2

    private var consecutiveAbsences = 0

    mutating func reset() {
        consecutiveAbsences = 0
    }

    /// Returns true only after consecutive positive absence samples. One adb
    /// glitch or a partially populated devices list cannot tear down a live
    /// wired session, but a real unplug is still confirmed within two probes.
    mutating func observe(_ sample: USBPhysicalPresenceSample) -> Bool {
        switch sample {
        case .present:
            consecutiveAbsences = 0
            return false
        case .absent:
            consecutiveAbsences += 1
            return consecutiveAbsences >= Self.requiredConsecutiveAbsences
        case .inconclusive:
            return false
        }
    }

    /// Prefer the serial that adb reverse was configured for. Without that
    /// binding, any physical USB device counts as presence; the unbound path is
    /// only a fallback for older sessions and multi-device setups remain a
    /// documented limitation there.
    static func sample(readySerials: [String]?, boundSerial: String?) -> USBPhysicalPresenceSample {
        guard let readySerials else { return .inconclusive }
        if let boundSerial, !boundSerial.isEmpty {
            return readySerials.contains(boundSerial) ? .present : .absent
        }
        return readySerials.isEmpty ? .absent : .present
    }
}
