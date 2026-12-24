import Foundation

/// Decides whether a paired tablet that asks for Wi-Fi while the Mac is in USB
/// mode may move the Mac to wireless.
///
/// Both apps have their own USB/Wireless switch. When they disagreed the Mac
/// dropped every request without a reason and the only way out was to walk
/// through both apps. The tablet has already proved it holds the pairing token
/// by the time this is asked.
enum WirelessRequestPolicy {
    /// Choosing USB on the Mac has to win over a tablet that is still retrying
    /// its previous Wi-Fi session.
    static let explicitUSBChoiceHold: Duration = .seconds(60)

    static func shouldSwitchToWireless(
        enabled: Bool,
        consented: Bool = true,
        hasPairedDevice: Bool,
        clientConnected: Bool,
        sinceExplicitUSBChoice: Duration?
    ) -> Bool {
        guard enabled, consented, hasPairedDevice, !clientConnected else { return false }
        return sinceExplicitUSBChoice.map { $0 >= explicitUSBChoiceHold } ?? true
    }
}

/// Which mode the server starts in when the app launches.
enum StartupMode: String, CaseIterable {
    case lastUsed
    case usb
    case wireless

    func resolved(lastUsed: ConnectionMode) -> ConnectionMode {
        switch self {
        case .lastUsed: return lastUsed
        case .usb: return .usb
        case .wireless: return .wireless
        }
    }
}
