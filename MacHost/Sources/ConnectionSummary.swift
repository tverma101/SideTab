import SwiftUI

/// One answer to "can the tablet connect right now, and if not, what do I do?".
///
/// The checklist rows below it report each part separately. This picks the one
/// part that matters, so the settings window and the menu agree on it.
struct ConnectionSummary: Equatable {
    enum Tone: Equatable {
        case idle, waiting, connected, attention
    }

    let tone: Tone
    let title: String
    let detail: String?
    let offersRepair: Bool

    init(
        mode: ConnectionMode,
        isStarting: Bool,
        isRunning: Bool,
        clientConnected: Bool,
        deviceName: String?,
        adbInstalled: Bool,
        usbStatus: ADBUSBDeviceStatus,
        reverseConfigured: Bool,
        repairInFlight: Bool,
        listeningAddress: String?,
        notice: String?
    ) {
        func make(_ tone: Tone, _ title: String, _ detail: String?, repair: Bool = false) -> (Tone, String, String?, Bool) {
            (tone, title, detail, repair)
        }

        let summary: (Tone, String, String?, Bool)
        if clientConnected {
            let via = mode == .usb ? "USB" : "Wi-Fi"
            summary = make(.connected, deviceName.map { "Connected to \($0)" } ?? "Tablet connected over \(via)", notice)
        } else if isStarting {
            summary = make(.waiting, "Starting…", notice)
        } else if !isRunning {
            summary = make(.idle, "Stopped", "Start streaming to let the tablet connect.")
        } else if mode == .wireless {
            summary = listeningAddress == nil
                ? make(.attention, "This Mac is not on a network", "Join the same Wi-Fi as the tablet, or choose USB.")
                : make(.waiting, "Waiting for the tablet over Wi-Fi", notice ?? "Choose Wireless on the tablet, then tap Reconnect.")
        } else if repairInFlight {
            summary = make(.waiting, "Repairing the USB bridge…", nil)
        } else {
            switch usbStatus {
            case .attachedButUnlisted:
                summary = make(.attention, "ADB lost the tablet", "The cable is fine. Repair the USB bridge or replug it.", repair: true)
            case .serverUnreachable:
                summary = make(.attention, "ADB is not responding", "Repair the USB bridge to restart it.", repair: true)
            case .authorizationRequired:
                summary = make(.attention, "Tablet has not allowed this Mac", "Unlock the tablet and tap Allow USB debugging.")
            case .offline:
                summary = make(.attention, "Tablet is offline", "Unlock it and replug the cable.")
            case .connected where reverseConfigured:
                summary = make(.waiting, "Waiting for the tablet over USB", "Tap Connect on the tablet.")
            case .connected:
                summary = make(.waiting, "Setting up the USB bridge…", nil)
            case .notDetected where !adbInstalled:
                summary = make(.waiting, "Waiting for the tablet over USB", "USB needs ADB, which was not found on this Mac.")
            case .notDetected:
                summary = make(.waiting, "Waiting for the tablet over USB", "Connect the cable, or choose Wireless on the tablet.")
            }
        }
        (tone, title, detail, offersRepair) = summary
    }

    init(settings: DisplaySettings, runtime: DisplayRuntimeState, isStarting: Bool = false) {
        self.init(
            mode: settings.connectionMode,
            isStarting: isStarting,
            isRunning: runtime.isRunning,
            clientConnected: runtime.clientConnected,
            deviceName: runtime.currentWirelessDevice,
            adbInstalled: runtime.adbInstalled,
            usbStatus: runtime.usbDeviceStatus,
            reverseConfigured: runtime.adbReverseConfigured,
            repairInFlight: runtime.usbRepairInFlight,
            listeningAddress: runtime.listeningAddress,
            notice: runtime.connectionNotice
        )
    }
}

struct ConnectionSummaryView: View {
    @ObservedObject var settings: DisplaySettings
    @ObservedObject var runtime: DisplayRuntimeState

    var body: some View {
        let summary = ConnectionSummary(settings: settings, runtime: runtime)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol(for: summary.tone))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(color(for: summary.tone))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title)
                    .font(.system(size: 12, weight: .semibold))
                if let detail = summary.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if summary.offersRepair {
                Button("Repair") { settings.onRepairUSBBridge?() }
                    .controlSize(.small)
                    .help("Restarts ADB on this Mac. Other tools using ADB lose their connection.")
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
    }

    // Shape as well as colour, so the state reads without colour vision.
    private func symbol(for tone: ConnectionSummary.Tone) -> String {
        switch tone {
        case .idle: return "stop.circle"
        case .waiting: return "hourglass"
        case .connected: return "checkmark.circle.fill"
        case .attention: return "exclamationmark.triangle.fill"
        }
    }

    private func color(for tone: ConnectionSummary.Tone) -> Color {
        switch tone {
        case .idle, .waiting: return .secondary
        case .connected: return .green
        case .attention: return .orange
        }
    }
}
