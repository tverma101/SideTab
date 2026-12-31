import Cocoa
import SwiftUI
import Combine
import ApplicationServices
import os.log
@preconcurrency import ScreenCaptureKit

// Debug logging stays callable from latency-sensitive capture/network/input
// paths; all formatting and disk I/O are delegated to the bounded async sink.
func debugLog(_ message: String) {
    AsyncDebugLogger.shared.log(message)
}

// MARK: - Gesture State Machine

enum GestureState {
    case idle
    case pending          // Touch down, waiting to determine gesture
    case scrolling        // 1-finger scroll
    case longPressReady   // Long press detected, waiting for drag or release
    case dragging         // Long press + drag (left mouse drag)
    case twoFingerScroll  // 2-finger scroll
    case pinching         // Pinch zoom
}

struct GestureThresholds {
    static let tapMaxDistance: CGFloat = 15
    static let tapMaxTime: UInt64 = 250_000_000       // 250ms
    static let doubleTapMaxTime: UInt64 = 400_000_000  // 400ms
    static let doubleTapMaxDistance: CGFloat = 20
    static let longPressTime: UInt64 = 500_000_000     // 500ms
    static let scrollSensitivity: CGFloat = 1.2
    static let pinchMinDistance: CGFloat = 20
    static let minTouchInterval: UInt64 = 8_000_000    // ~120Hz
}

private extension Float {
    var clampedUnit: Float { isFinite ? Swift.min(Swift.max(self, 0), 1) : 0 }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var streamingServer: StreamingServer?
    // Main-actor-owned state. A successful reset can land while startServer
    // is loading a token off-main, before a server is published.
    @MainActor private(set) var pairingStartupRevision: UInt64 = 0
    private var latestPairingToken: Data?
    private var publishedServerMode: ConnectionMode?
    // Latched alongside startGeneration. The currently selected setting can
    // change before a mode-change task or a consent revocation is delivered.
    @MainActor private var pendingStartMode: ConnectionMode?
    /// WirelessSectionModel reads this on main alongside its other QR state.
    var pairingTokenForQR: Data? { latestPairingToken }
    var screenCapture: ScreenCapture?
    var virtualDisplayManager: VirtualDisplayManager?
    var brightnessMonitor: BrightnessMonitor?
    var nativeBrightness: NativeBrightnessController?
    /// Mirrors Night Shift into the tablet's Eye comfort shield while a
    /// client is connected (NightShiftMonitor.swift).
    @MainActor private lazy var nightShiftMirror = NightShiftMirror()
    var idleSleepMonitor: IdleSleepMonitor?
    var settings = DisplaySettings()
    var runtime = DisplayRuntimeState()
    var performance = DisplayPerformanceState()
    var settingsWindow: SettingsWindowController?
    var statusItem: NSStatusItem?
    var pairedDeviceStore = PairedDeviceStore()
    /// Name of the wireless device currently streaming (nil when no wireless client is active).
    /// Used to snapshot the disconnect time and identify the live paired-device row.
    private var currentWirelessDevice: String?
    private var cancellables = Set<AnyCancellable>()
    /// Owned by `updateStatusRefreshTimer()`: armed only while the settings
    /// window is visible or the server is running, so a menu-bar-resident,
    /// stopped host has no status wakeups at all. Internal (not private) so
    /// the lifecycle tests can observe it.
    var statusRefreshTimer: Timer?
    /// One-shot timer that ends the 8 s post-replug 2 s refresh window and
    /// returns a hidden USB host to its 10 s background cadence.
    private var replugRecoveryEndTimer: Timer?
    private var screenParametersObserver: NSObjectProtocol?
    /// Per-session `CGDisplayBounds` cache (invalidated on screen-parameter
    /// changes and server teardown) instead of WindowServer IPC per
    /// touch/stylus event at 120–240 Hz.
    let displayBoundsCache = DisplayBoundsCache()
    /// Off-main surface probe (screen-recording preflight, accessibility
    /// trust, LAN address) replacing those synchronous calls on the 2 s
    /// main-actor tick. Generation-fenced and single-flight like the other
    /// background probes; cadence-gated to 10 s plus window-present forces.
    private var surfaceProbeInFlight = false
    private var surfaceProbeStartedAt: Date?
    private var surfaceProbeGeneration: UInt64 = 0
    private var pendingForcedSurfaceProbe = false
    private var lastSurfaceProbeAt: ContinuousClock.Instant?
    /// Off-main IOKit registry scans replacing synchronous
    /// `registryAttachments()` walks on the main actor (disconnect detection
    /// while connected, replug detection while disconnected). Single-flight
    /// with generation + state fences so probes cannot pile up even after a
    /// watchdog restart.
    private var registryProbeInFlight = false
    private var registryProbeStartedAt: Date?
    private var registryProbeGeneration: UInt64 = 0
    /// IOKit registry walks are cheap compared with adb, but not free enough
    /// for the 2 s settings tick: the connected-client removal check only
    /// needs the same 10 s cadence as the adb fallback.
    private var lastRegistryProbeAt: ContinuousClock.Instant?
    /// Visible checklist cadence, hidden USB background cadence, and the
    /// shorter post-replug recovery cadence. Kept as named constants so the
    /// timer interval and the in-tick gate cannot drift apart.
    static let visibleStatusRefreshInterval: TimeInterval = 2
    static let hiddenStatusRefreshInterval: TimeInterval = 10
    static let replugRecoveryStatusRefreshInterval: TimeInterval = 2
    static let usbReplugRecoveryWindow: TimeInterval = 8
    /// Periodic USB/surface probes are throttled just under the hidden 10 s
    /// timer so a tick that lands a few milliseconds early cannot skip a
    /// whole cycle and double the effective cadence.
    private static let periodicProbeInterval: Duration = .seconds(9)
    private static let hiddenStatusRefreshGateNs: UInt64 = 9_000_000_000
    private static let replugRecoveryStatusRefreshGateNs: UInt64 = 1_500_000_000
    private var replugProbeInFlight = false
    private var replugProbeStartedAt: Date?
    private var replugProbeGeneration: UInt64 = 0
    private struct StatsDeliveryState {
        var settingsWindowVisible = false
        var latestSample: (event: StreamingServer.SessionEvent, fps: Double, bitrate: Double)?
    }
    /// Leaf lock bridging `frameQueue` stat samples and the MainActor settings
    /// window so a hidden window skips the 1 Hz `Task { @MainActor }` wakeup
    /// entirely while still populating the newest sample the instant it opens.
    private let statsDeliveryState = OSAllocatedUnfairLock(initialState: StatsDeliveryState())
    private var lastBackgroundStatusRefreshNs: UInt64 = 0
    private var usbPresenceSession: StreamingServer.SessionEvent?
    private var usbPresencePolicy = USBPhysicalPresencePolicy()
    private var usbPresenceProbeInFlight: StreamingServer.SessionEvent?
    private var lastUSBPresenceProbe: ContinuousClock.Instant?
    private var lastUSBControlRepair: ContinuousClock.Instant?
    private var usbReplugDetectionArmed = false
    /// Internal so lifecycle tests can simulate the post-replug recovery
    /// window without an IOKit walk.
    var usbReplugRecoveryUntil: ContinuousClock.Instant?
    /// Prevent overlapping adb subprocess probes when a device or adb server
    /// is slow to answer. The status UI is best-effort; it must never queue
    /// work faster than the connection backend can finish it. The start time
    /// is kept so a probe that never returns cannot latch the flag forever.
    private var statusRefreshInFlight = false
    private var statusRefreshStartedAt: Date?
    private var statusRefreshGeneration: UInt64 = 0
    /// A replug can leave adb reverse unavailable for several retry intervals.
    /// Serialize the self-healing repair so status ticks cannot start a second
    /// repair while the first one is still retrying.
    private var adbReverseRepairInFlight = false
    private var adbReverseRepairStartedAt: Date?
    private var adbReverseRepairGeneration: UInt64 = 0
    private var adbReverseRepairJob: Task<Void, Never>?
    /// The manual USB bridge repair has the same latch discipline: a user
    /// click must not queue a second kill-server while one is still running,
    /// but a wedged repair must also not disable the button forever.
    private var usbRepairStartedAt: Date?
    private var usbRepairGeneration: UInt64 = 0
    /// Cached Accessibility trust state to avoid TCC IPC on every 120–240 Hz
    /// touch/stylus packet. Refreshed on launch, permission checks, and status ticks.
    private var accessibilityTrusted = false
    /// Cancellation token for startServer(), which runs on the Swift
    /// cooperative pool while stopServer() runs on the main thread. Also owns
    /// the "already starting" reentrancy latch.
    private let startGeneration = StartGeneration()
    /// Main-actor fence for every server-originated callback. Callbacks run on
    /// StreamingServer's own queues and then hop to @MainActor, so the hop can
    /// land after the session that produced them ended — or after a newer
    /// server was published. Every callback revalidates the exact server
    /// instance, the session generation captured synchronously at invocation,
    /// AND that generation against the live server's current snapshot before
    /// it is allowed to touch runtime state.
    private var serverEventGate = ServerEventGate()
    /// Display transform published for StreamingServer's network queue.
    private let displayTransformStore = DisplayTransformStore()
    private var isStartingServer: Bool { startGeneration.hasInFlightStart }
    @MainActor private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("✅ App launched")

        // Constructing the mirror starts any pending-restore retry even when
        // no tablet reconnects during this launch.
        _ = nightShiftMirror

        nativeBrightness = NativeBrightnessController()
        nativeBrightness?.onBrightness = { [weak self] level in
            self?.streamingServer?.sendBrightness(level)
        }

        // Create menu bar item
        setupMenuBar()

        // Setup settings window
        setupSettingsWindow()

        // Resolve the startup mode before the mode observer exists. Assigning
        // it afterwards made every launch start the server, tear it down and
        // start it again.
        if settings.autoStartStreamingOnLaunch {
            settings.connectionMode = settings.startupMode.resolved(lastUsed: settings.connectionMode)
        }

        // Setup settings observers
        setupSettingsObservers()

        // Check permissions
        Task {
            await checkPermissions()
        }

        // Periodic status refresh for the per-mode checklist (ADB / WiFi /
        // Listening IP). Armed only while there is work for it (window
        // visible or server running) — see `updateStatusRefreshTimer()`.
        Task { @MainActor [weak self] in
            self?.updateStatusRefreshTimer()
        }
        // Cached display bounds must not outlive a display reconfiguration.
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.displayBoundsCache.invalidate()
        }
        // Initial refresh so the UI isn't blank for 2 seconds.
        Task { @MainActor in
            refreshStatusIndicators()
        }

        if DaemonManager.shared.isEnabled {
            print("🚀 Launch at Login is enabled - starting silently in background")
            // Do not show settings window automatically.
            // applicationShouldHandleReopen will show it if the user manually launched the app.
        } else {
            showSettings()
        }

        // Declarative auto-start (no Mac interaction): start the server in the
        // chosen Startup mode if enabled. No blocking permission modal here —
        // it cannot be acted on when the Mac is headless.
        if settings.autoStartStreamingOnLaunch {
            // The startup mode was resolved into connectionMode above. Legacy
            // wireless preferences are not consent for the unencrypted link.
            guard settings.permitsConnection(mode: settings.connectionMode) else {
                debugLog("Wireless auto-start blocked: unencrypted transport consent is required")
                return
            }
            Task {
                // CAMPAIGN FORK: forceStart bypass (proven pattern) — skips the
                // permission/SCShareableContent dance so cold starts bind fast
                // (the experiment runner depends on deterministic startup).
                if UserDefaults.standard.bool(forKey: "SideScreen_forceStart") {
                    debugLog("FORCE-START active — bypassing permission checks entirely")
                    await self.startServer()
                } else {
                    await self.checkPermissions()
                    if self.runtime.hasScreenRecordingPermission {
                        await self.startServer()
                    } else {
                        debugLog("Auto-start skipped: Screen Recording permission not granted")
                    }
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showSettings()
        }
        return true
    }

    @MainActor
    private func refreshStatusIndicators(forceSurfaceProbe: Bool = false) {
        guard !isTerminating else { return }
        let settingsVisible = settingsWindow?.window?.isVisible == true
        guard settingsVisible || runtime.isRunning else { return }
        let usbDisplaySleeping = settings.connectionMode == .usb && screenCapture?.displaySleeping == true
        if settings.connectionMode == .usb, runtime.clientConnected, let server = streamingServer {
            probeUSBPhysicalPresenceIfDue(server: server)
            repairMissingUSBControl(server: server)
        }
        // A hidden, disconnected service still checks for a replug so it can
        // repair adb reverse, but it does not need the visible checklist's
        // two-second cadence. Skip actively streaming sessions; a standby
        // session's quiet socket is not proof that the USB cable and reverse
        // mapping are still present, so it keeps the existing 10s probe cadence.
        if !settingsVisible {
            if runtime.clientConnected && !usbDisplaySleeping { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let repairingReplug = usbReplugRecoveryUntil.map { ContinuousClock.now < $0 } ?? false
            let refreshInterval: UInt64 = repairingReplug
                ? Self.replugRecoveryStatusRefreshGateNs
                : Self.hiddenStatusRefreshGateNs
            if lastBackgroundStatusRefreshNs > 0,
               now >= lastBackgroundStatusRefreshNs,
               now - lastBackgroundStatusRefreshNs < refreshInterval {
                return
            }
            lastBackgroundStatusRefreshNs = now
        }

        // Replug detection runs at the visible 2 s cadence or the hidden 10 s
        // cadence (the hidden gate above returns early when not due). The
        // IOKit registry walk itself is off-main and single-flight — see
        // `startReplugRegistryProbeIfNeeded`.
        if settings.connectionMode == .usb, !runtime.clientConnected, usbReplugDetectionArmed,
           let serial = usbPresencePolicy.boundSerial, let oldID = usbPresencePolicy.boundRegistryID {
            startReplugRegistryProbeIfNeeded(serial: serial, oldRegistryID: oldID)
        }

        // Permission/LAN surface state (screen-recording preflight,
        // accessibility trust, LAN address) refreshes off the main actor at
        // a 10 s cadence, forced immediately when the settings window is
        // presented. None of the three needs 2 s freshness, and none of them
        // should pay TCC/interface IPC on the main-actor tick.
        let cadenceDue = lastSurfaceProbeAt.map { ContinuousClock.now - $0 >= Self.periodicProbeInterval } ?? true
        let surfaceProbeDue = forceSurfaceProbe || cadenceDue
        if surfaceProbeDue {
            startSurfaceProbeIfNeeded(forced: forceSurfaceProbe)
        }

        // Wireless streaming never needs ADB. Avoid spawning the detached USB
        // checklist task (and avoid PATH/which work in adbInstalled) on every
        // wireless status tick.
        guard settings.connectionMode == .usb else {
            if runtime.adbInstalled { runtime.adbInstalled = false }
            if runtime.usbDeviceConnected { runtime.usbDeviceConnected = false }
            if runtime.usbDeviceStatus != .notDetected { runtime.usbDeviceStatus = .notDetected }
            if runtime.adbReverseConfigured { runtime.adbReverseConfigured = false }
            return
        }

        // Once the loopback stream is actively streaming, it is already proof
        // that the selected USB reverse mapping works. Do not keep spawning adb
        // while the latency-sensitive capture/send path is active. During
        // display standby there are no video bytes to prove the cable path, so
        // the existing cadenced probe continues instead of trusting a quiet socket.
        if runtime.isRunning && runtime.clientConnected && !usbDisplaySleeping {
            if !runtime.adbInstalled { runtime.adbInstalled = true }
            if !runtime.usbDeviceConnected { runtime.usbDeviceConnected = true }
            if runtime.usbDeviceStatus != .connected(serial: nil) { runtime.usbDeviceStatus = .connected(serial: nil) }
            if !runtime.adbReverseConfigured { runtime.adbReverseConfigured = true }
            return
        }

        let activeServerID = streamingServer.map(ObjectIdentifier.init)
        let videoPort = streamingServer?.videoPortNumber ?? settings.port
        let port = Int(videoPort)
        let controlPort = Int(streamingServer?.controlPortNumber ?? ControlPortResolver.effective(videoPort: videoPort))

        if statusRefreshInFlight,
           !BackgroundProbeWatchdog.isStale(startedAt: statusRefreshStartedAt, now: Date()) {
            return
        }
        if statusRefreshInFlight {
            debugLog("⏱️ USB status watchdog fired — the previous adb probe never returned")
        }
        statusRefreshInFlight = true
        statusRefreshStartedAt = Date()
        statusRefreshGeneration &+= 1
        let probeGeneration = statusRefreshGeneration

        Task.detached { [weak self] in
            // All adb/path/process work stays off the main actor. A stuck adb
            // server must not make the settings window or touch path hitch.
            let adbInstalled = StatusDetector.adbInstalled()
            let usbDeviceStatus = StatusDetector.usbDeviceStatus()
            let usbSerial = usbDeviceStatus.readySerial
            let isConnected = usbDeviceStatus.isConnected
            let reverseOK = usbSerial.map { serial in
                StatusDetector.adbReverseConfigured(serial: serial, port: port)
                    && StatusDetector.adbReverseConfigured(serial: serial, port: controlPort)
            } ?? false
            await MainActor.run { [weak self] in
                guard let self = self, self.statusRefreshGeneration == probeGeneration else { return }
                self.statusRefreshInFlight = false
                self.statusRefreshStartedAt = nil

                // Ignore a stale USB probe that completed after a mode/port
                // change. The next timer tick will probe the new state.
                guard self.settings.connectionMode == .usb,
                      self.streamingServer.map(ObjectIdentifier.init) == activeServerID,
                      self.streamingServer != nil || Int(self.settings.port) == port else { return }

                if self.runtime.adbInstalled != adbInstalled { self.runtime.adbInstalled = adbInstalled }
                if self.runtime.usbDeviceStatus != usbDeviceStatus { self.runtime.usbDeviceStatus = usbDeviceStatus }
                if self.runtime.usbDeviceConnected != usbDeviceStatus.isConnected { self.runtime.usbDeviceConnected = usbDeviceStatus.isConnected }
                if self.runtime.adbReverseConfigured != reverseOK { self.runtime.adbReverseConfigured = reverseOK }

                if let serial = usbSerial,
                   self.settings.connectionMode == .usb,
                   isConnected,
                   self.runtime.isRunning,
                   !reverseOK {
                    self.scheduleADBReverseRepair(serial: serial)
                }
            }
        }
    }

    @MainActor
    private func probeUSBPhysicalPresenceIfDue(server: StreamingServer, allowRegistryProbe: Bool = true) {
        let snapshot = server.currentSessionSnapshot()
        guard snapshot.live else { return }
        let event = StreamingServer.SessionEvent(serverID: snapshot.serverID, sessionGeneration: snapshot.generation)
        guard event == usbPresenceSession else { return }

        // A known registry attachment is cheaper and more stable than `adb
        // devices` every ten seconds. The walk runs off-main and
        // single-flight (`startRegistryProbeIfNeeded`); when the registry
        // enumeration itself fails, its completion falls back here with
        // `allowRegistryProbe: false` so the adb presence probe below still
        // provides the evidence, exactly as before.
        if allowRegistryProbe, usbPresencePolicy.boundRegistryID != nil {
            startRegistryProbeIfNeeded(server: server, event: event)
            return
        }

        let now = ContinuousClock.now
        guard usbPresenceProbeInFlight != event,
              lastUSBPresenceProbe.map({ now - $0 >= Self.periodicProbeInterval }) ?? true else { return }
        let needsBinding = usbPresencePolicy.boundSerial == nil
        let port = Int(server.videoPortNumber)
        usbPresenceProbeInFlight = event
        lastUSBPresenceProbe = now

        Task.detached(priority: .utility) { [weak self, weak server] in
            let verified = needsBinding ? StatusDetector.physicalUSBClientSerial(videoPort: port) : nil
            let attachments = verified != nil ? USBPhysicalPresencePolicy.registryAttachments() : nil
            let serials = needsBinding ? nil : StatusDetector.physicalUSBSerialsForPresence()
            await MainActor.run { [weak self, weak server] in
                guard let self, self.usbPresenceProbeInFlight == event else { return }
                self.usbPresenceProbeInFlight = nil
                guard let server, self.streamingServer === server,
                      self.settings.connectionMode == .usb,
                      self.usbPresenceSession == event,
                      server.currentSessionEvent() == event else { return }
                if let verified {
                    self.usbPresencePolicy.bind(serial: verified, attachments: attachments)
                } else if self.usbPresencePolicy.adbAttachmentWasRemoved(physicalSerials: serials) {
                    debugLog("Physical USB absence confirmed; retiring the wired client")
                    server.disconnectClientForTransportLoss(expected: event)
                }
            }
        }
    }

    /// Off-main IOKit registry walk for the connected-client removal check.
    /// Single-flight (with the usual stale watchdog) and fenced on the bound
    /// registry ID + session event, so a late completion from a previous
    /// binding cannot retire the current client. A nil enumeration (IOKit
    /// walk failed) falls back to the adb presence probe, as before.
    @MainActor
    private func startRegistryProbeIfNeeded(server: StreamingServer, event: StreamingServer.SessionEvent) {
        if registryProbeInFlight {
            guard BackgroundProbeWatchdog.isStale(startedAt: registryProbeStartedAt, now: Date()) else { return }
            debugLog("⏱️ USB registry probe watchdog fired — the previous walk never returned")
            registryProbeGeneration &+= 1
        } else if let last = lastRegistryProbeAt,
                  ContinuousClock.now - last < Self.periodicProbeInterval {
            return
        }
        guard let boundID = usbPresencePolicy.boundRegistryID else { return }
        registryProbeInFlight = true
        registryProbeStartedAt = Date()
        lastRegistryProbeAt = .now
        registryProbeGeneration &+= 1
        let generation = registryProbeGeneration
        Task.detached(priority: .utility) { [weak self, weak server] in
            let attachments = USBPhysicalPresencePolicy.registryAttachments()
            await MainActor.run { [weak self, weak server] in
                guard let self, self.registryProbeGeneration == generation else { return }
                self.registryProbeInFlight = false
                self.registryProbeStartedAt = nil
                guard let server, self.streamingServer === server,
                      self.settings.connectionMode == .usb,
                      self.usbPresenceSession == event,
                      server.currentSessionEvent() == event,
                      self.usbPresencePolicy.boundRegistryID == boundID else { return }
                guard let attachments else {
                    self.probeUSBPhysicalPresenceIfDue(server: server, allowRegistryProbe: false)
                    return
                }
                if self.usbPresencePolicy.registryAttachmentWasRemoved(from: attachments) {
                    debugLog("USB registry attachment removed; retiring the wired client")
                    server.disconnectClientForTransportLoss(expected: event)
                }
            }
        }
    }

    /// Off-main IOKit registry walk for the disconnected replug check.
    /// Single-flight with generation + bound serial/registry-ID fences: the
    /// completion only arms the recovery window if the binding it probed is
    /// still the live one and a *new* attachment for the same serial appeared.
    @MainActor
    private func startReplugRegistryProbeIfNeeded(serial: String, oldRegistryID: UInt64) {
        if replugProbeInFlight {
            guard BackgroundProbeWatchdog.isStale(startedAt: replugProbeStartedAt, now: Date()) else { return }
            debugLog("⏱️ USB replug registry probe watchdog fired — the previous walk never returned")
            replugProbeGeneration &+= 1
        }
        replugProbeInFlight = true
        replugProbeStartedAt = Date()
        replugProbeGeneration &+= 1
        let generation = replugProbeGeneration
        Task.detached(priority: .utility) { [weak self] in
            let attachments = USBPhysicalPresencePolicy.registryAttachments()
            await MainActor.run { [weak self] in
                guard let self, self.replugProbeGeneration == generation else { return }
                self.replugProbeInFlight = false
                self.replugProbeStartedAt = nil
                guard self.usbReplugDetectionArmed,
                      self.usbPresencePolicy.boundSerial == serial,
                      self.usbPresencePolicy.boundRegistryID == oldRegistryID,
                      !self.runtime.clientConnected,
                      let attachments,
                      attachments.contains(where: { $0.key != oldRegistryID && $0.value == serial }) else { return }
                self.usbReplugDetectionArmed = false
                self.usbReplugRecoveryUntil = .now + .seconds(Self.usbReplugRecoveryWindow)
                self.lastBackgroundStatusRefreshNs = 0
                self.updateStatusRefreshTimer()
                self.scheduleReplugRecoveryEnd()
            }
        }
    }

    /// Off-main permission/LAN surface probe (screen-recording preflight,
    /// accessibility trust, LAN address). Generation-fenced and
    /// single-flight; the 10 s cadence is enforced by the caller via
    /// `lastSurfaceProbeAt`, stamped when the probe starts.
    @MainActor
    private func startSurfaceProbeIfNeeded(forced: Bool = false) {
        if surfaceProbeInFlight {
            guard BackgroundProbeWatchdog.isStale(startedAt: surfaceProbeStartedAt, now: Date()) else {
                if forced { pendingForcedSurfaceProbe = true }
                return
            }
            debugLog("⏱️ Surface probe watchdog fired — the previous probe never returned")
            surfaceProbeGeneration &+= 1
        }
        pendingForcedSurfaceProbe = false
        surfaceProbeInFlight = true
        surfaceProbeStartedAt = Date()
        surfaceProbeGeneration &+= 1
        let generation = surfaceProbeGeneration
        lastSurfaceProbeAt = .now
        Task.detached(priority: .utility) { [weak self] in
            let screenRecordingAllowed = CGPreflightScreenCaptureAccess()
            let trusted = AXIsProcessTrusted()
            let lanAddress = LANAddressResolver.primaryHost()
            await MainActor.run { [weak self] in
                guard let self, self.surfaceProbeGeneration == generation else { return }
                self.surfaceProbeInFlight = false
                self.surfaceProbeStartedAt = nil
                if self.runtime.hasScreenRecordingPermission != screenRecordingAllowed {
                    self.runtime.hasScreenRecordingPermission = screenRecordingAllowed
                }
                self.accessibilityTrusted = trusted
                if self.runtime.hasAccessibilityPermission != trusted {
                    self.runtime.hasAccessibilityPermission = trusted
                }
                if trusted { self.accessibilityWarningShown = false }
                let wifiUp = lanAddress != nil
                if self.runtime.wifiConnected != wifiUp { self.runtime.wifiConnected = wifiUp }
                if self.runtime.listeningAddress != lanAddress { self.runtime.listeningAddress = lanAddress }
                if self.pendingForcedSurfaceProbe {
                    self.pendingForcedSurfaceProbe = false
                    self.startSurfaceProbeIfNeeded(forced: false)
                }
            }
        }
    }

    /// Desired status-refresh cadence, or nil when no timer should exist.
    /// Visible settings need the 2 s checklist; a hidden USB server only has
    /// background replug/presence/control self-heal (10 s, or 2 s during the
    /// short post-replug recovery window); a hidden wireless server has no
    /// background work at all, so it owns no timer.
    static func statusRefreshInterval(
        settingsVisible: Bool,
        running: Bool,
        connectionMode: ConnectionMode,
        repairingReplug: Bool
    ) -> TimeInterval? {
        if settingsVisible { return visibleStatusRefreshInterval }
        guard running, connectionMode == .usb else { return nil }
        return repairingReplug ? replugRecoveryStatusRefreshInterval : hiddenStatusRefreshInterval
    }

    /// The status timer exists only while it has work: the settings window is
    /// visible (2 s checklist cadence), a hidden USB server is running
    /// (background replug/presence self-heal at the 10 s cadence, 2 s during
    /// replug recovery), or a hidden wireless server is running (no timer —
    /// zero idle wakeups). Menu-bar resident and stopped, it owns no timer.
    @MainActor
    func updateStatusRefreshTimer() {
        let settingsVisible = settingsWindow?.window?.isVisible == true
        let repairingReplug = usbReplugRecoveryUntil.map { ContinuousClock.now < $0 } ?? false
        if !repairingReplug {
            usbReplugRecoveryUntil = nil
            replugRecoveryEndTimer?.invalidate()
            replugRecoveryEndTimer = nil
        }
        guard let interval = Self.statusRefreshInterval(
            settingsVisible: settingsVisible,
            running: runtime.isRunning,
            connectionMode: settings.connectionMode,
            repairingReplug: repairingReplug
        ) else {
            stopStatusRefreshTimerIfNeeded()
            return
        }
        if let timer = statusRefreshTimer, timer.timeInterval == interval { return }
        stopStatusRefreshTimerIfNeeded()
        startStatusRefreshTimerIfNeeded(interval: interval)
    }

    @MainActor
    func startStatusRefreshTimerIfNeeded(interval: TimeInterval = visibleStatusRefreshInterval) {
        guard statusRefreshTimer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshStatusIndicators()
            }
        }
        timer.tolerance = min(1.0, interval * 0.25)
        RunLoop.main.add(timer, forMode: .default)
        statusRefreshTimer = timer
    }

    @MainActor
    func stopStatusRefreshTimerIfNeeded() {
        statusRefreshTimer?.invalidate()
        statusRefreshTimer = nil
    }

    /// Ends the post-replug 2 s refresh window and returns a hidden USB host
    /// to its 10 s background cadence.
    @MainActor
    private func scheduleReplugRecoveryEnd() {
        replugRecoveryEndTimer?.invalidate()
        let timer = Timer(timeInterval: Self.usbReplugRecoveryWindow, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.replugRecoveryEndTimer = nil
                self.usbReplugRecoveryUntil = nil
                self.updateStatusRefreshTimer()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        replugRecoveryEndTimer = timer
    }

    /// Arm the short post-disconnect fast-refresh window and invalidate cached
    /// ADB state so a dropped `adb reverse` tunnel (e.g. from an external ADB
    /// or `adbd` restart) is repaired before the tablet's first 2.5 s resume
    /// retry instead of waiting for the 10 s hidden background cadence.
    @MainActor
    func beginUSBDisconnectRecovery(refreshImmediately: Bool = true) {
        guard settings.connectionMode == .usb, runtime.isRunning, !isTerminating else { return }
        StatusDetector.invalidateDevicesOutputCache()
        StatusDetector.invalidateReverseListCache()
        usbReplugRecoveryUntil = .now + .seconds(Self.usbReplugRecoveryWindow)
        lastBackgroundStatusRefreshNs = 0
        updateStatusRefreshTimer()
        scheduleReplugRecoveryEnd()
        if refreshImmediately {
            refreshStatusIndicators()
        }
    }

    @MainActor
    private func repairMissingUSBControl(server: StreamingServer) {
        guard let serial = usbPresencePolicy.boundSerial else { return }
        let now = ContinuousClock.now
        guard lastUSBControlRepair.map({ now - $0 >= Self.periodicProbeInterval }) ?? true else { return }
        guard !server.hasControlConnection else { return }
        lastUSBControlRepair = now
        scheduleADBReverseRepair(serial: serial, controlOnly: true)
    }

    @MainActor
    private func scheduleADBReverseRepair(serial: String, controlOnly: Bool = false) {
        if adbReverseRepairInFlight {
            // A wedged adb can never clear this latch by itself, and this latch
            // is the only thing that gates the self-healing repair.
            guard BackgroundProbeWatchdog.isStale(
                startedAt: adbReverseRepairStartedAt,
                now: Date()
            ) else {
                return
            }
            debugLog("⏱️ USB bridge repair watchdog fired — the previous repair never returned")
            cancelADBReverseRepair()
        }
        adbReverseRepairInFlight = true
        adbReverseRepairStartedAt = Date()
        adbReverseRepairGeneration &+= 1
        let repairGeneration = adbReverseRepairGeneration
        let videoPort = streamingServer?.videoPortNumber ?? settings.port
        let controlPort = streamingServer?.controlPortNumber ?? ControlPortResolver.effective(videoPort: videoPort)
        let ports = controlOnly ? [controlPort] : [videoPort, controlPort]
        debugLog("🔌 USB bridge missing while running — (re)establishing adb reverse for \(serial)")

        adbReverseRepairJob = Task { [weak self] in
            guard let self = self else { return }
            await self.setupADBReverse(serial: serial, ports: ports)
            await MainActor.run {
                guard self.adbReverseRepairGeneration == repairGeneration else { return }
                self.adbReverseRepairInFlight = false
                self.adbReverseRepairStartedAt = nil
                self.adbReverseRepairJob = nil
            }
        }
    }

    @MainActor
    private func cancelADBReverseRepair() {
        adbReverseRepairGeneration &+= 1
        adbReverseRepairJob?.cancel()
        adbReverseRepairJob = nil
        adbReverseRepairInFlight = false
        adbReverseRepairStartedAt = nil
    }

    /// Manual USB bridge repair (Repair USB Bridge button / menu item).
    ///
    /// The automatic checklist cannot recover a wedged ADB server: its repair
    /// gate needs a *successful* `adb devices` probe, so a dead server spins
    /// on "Not detected" forever. This is the only path that runs
    /// `adb kill-server`. Automatic behavior stays untouched — no timer ever
    /// restarts the ADB server, because other tooling on this Mac shares it.
    @MainActor
    @objc func repairUSBBridge() {
        guard settings.connectionMode == .usb else { return }
        if runtime.usbRepairInFlight {
            guard BackgroundProbeWatchdog.isStale(
                startedAt: usbRepairStartedAt,
                now: Date()
            ) else { return }
            debugLog("⏱️ Manual USB bridge repair watchdog fired — the previous repair never returned")
            runtime.usbRepairInFlight = false
            usbRepairStartedAt = nil
        }
        // A live session is itself proof the bridge works; restarting the ADB
        // server now would tear down the stream for no reason.
        if runtime.isRunning && runtime.clientConnected {
            runtime.usbRepairResult = "The USB bridge is working — the tablet is streaming. Nothing to repair."
            return
        }
        // Repair is exactly when cached adb state must not be trusted: force
        // the next probes to re-resolve the executable and re-run `adb
        // devices` instead of serving the 60 s / 3 s caches.
        StatusDetector.invalidateADBPathCache()
        StatusDetector.invalidateDevicesOutputCache()
        StatusDetector.invalidateReverseListCache()
        runtime.usbRepairInFlight = true
        usbRepairStartedAt = Date()
        usbRepairGeneration &+= 1
        let repairGeneration = usbRepairGeneration
        runtime.usbRepairResult = nil
        debugLog("🛠 Manual USB bridge repair requested")

        Task.detached { [weak self] in
            // kill-server + probe stay off the main actor; both are bounded
            // subprocess calls (ADBCommandRunner timeout + SIGKILL grace).
            let adbPath = StatusDetector.adbExecutablePath()
            let status: ADBUSBDeviceStatus
            if let adbPath {
                status = USBBridgeRepair.restartServerAndProbe(adbPath: adbPath)
            } else {
                // Nothing to restart. The checklist's "ADB installed: Missing"
                // row already explains the fix; say so in the result too.
                status = .notDetected
            }
            await MainActor.run { [weak self] in
                guard let self = self, self.usbRepairGeneration == repairGeneration else { return }
                self.usbRepairStartedAt = nil
                self.runtime.usbRepairInFlight = false

                // A probe that completed after a mode switch must not publish
                // USB state into the wireless checklist. The next tick will
                // probe the new mode instead.
                guard self.settings.connectionMode == .usb else { return }

                self.runtime.adbInstalled = adbPath != nil
                self.runtime.usbDeviceStatus = status
                self.runtime.usbDeviceConnected = status.isConnected
                if let serial = status.readySerial {
                    // The self-healing repair is the same path a replug takes:
                    // reuse it instead of duplicating the reverse setup here.
                    self.scheduleADBReverseRepair(serial: serial)
                }
                self.runtime.usbRepairResult = USBBridgeRepair.resultMessage(for: status)
            }
        }
    }

    @MainActor
    private func handleConnectionModeChange(to mode: ConnectionMode) async {
        guard settings.connectionMode == mode else { return }
        debugLog("Connection mode changed to: \(mode.rawValue)")
        // Disconnect any active client immediately (per spec §6 / fix #2).
        // A start that is still in flight is not running yet but is about to
        // be: reading runtime.isRunning alone silently discarded the mode
        // change while the ~55 s display-creation window was open.
        let wasRunning = runtime.isRunning || isStartingServer
        if wasRunning {
            stopServer()
        }
        if mode == .wireless {
            cancelADBReverseRepair()
            // The token is minted off-main by startServer() or the QR refresh;
            // do not pay synchronous Keychain IPC on the main actor here.
        }
        if wasRunning {
            await startServer()
        }
    }

    /// A paired tablet asked for Wi-Fi while this Mac is in USB mode.
    @MainActor
    func answerWirelessRequest(
        from deviceName: String,
        server: StreamingServer?,
        reply: @escaping (Bool) -> Void
    ) {
        guard let server, streamingServer === server, settings.connectionMode == .usb else {
            reply(false)
            return
        }
        let switching = WirelessRequestPolicy.shouldSwitchToWireless(
            enabled: settings.followTabletToWireless,
            // Without explicit consent the host must stay on USB instead of
            // promising a switch that beginStart() will refuse.
            consented: settings.permitsConnection(mode: .wireless),
            hasPairedDevice: !pairedDeviceStore.all().isEmpty,
            clientConnected: runtime.clientConnected,
            sinceExplicitUSBChoice: settings.lastExplicitUSBChoice.map { ContinuousClock.now - $0 }
        )
        reply(switching)
        guard switching else { return }
        Task { @MainActor [weak self, weak server] in
            // Let the reply reach the tablet before the restart closes its socket.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, let server, self.streamingServer === server,
                  self.settings.connectionMode == .usb, !self.runtime.clientConnected else { return }
            debugLog("Switching to wireless for paired tablet \(deviceName)")
            self.settings.connectionMode = .wireless
            self.runtime.connectionNotice = "Switched to Wireless because \(deviceName) asked for Wi-Fi."
        }
    }

    func setupSettingsObservers() {
        // `@Published` emits in `willSet`, before `settings.gamingBoost` mutates,
        // so compute bitrate/quality from the emitted value rather than reading
        // `settings.effectiveBitrate` / `settings.effectiveQuality`.
        settings.$gamingBoost
            .removeDuplicates()
            .dropFirst() // Skip initial value
            .sink { [weak self] gamingBoost in
                guard let self = self, self.runtime.isRunning else { return }
                print("🎮 Gaming Boost \(gamingBoost ? "ENABLED" : "DISABLED")")
                let bitrate = gamingBoost ? 1000 : self.settings.bitrate
                let quality = gamingBoost ? "ultralow" : self.settings.quality
                self.screenCapture?.updateEncoderSettings(
                    bitrateMbps: bitrate,
                    quality: quality,
                    gamingBoost: gamingBoost
                )
            }
            .store(in: &cancellables)

        // Observer for bitrate/quality changes (when Gaming Boost is off).
        // Debounced + de-duplicated: a slider drag used to reconfigure the
        // encoder on every published tick; 200 ms of quiet settles it once.
        Publishers.CombineLatest(settings.$bitrate, settings.$quality)
            .dropFirst()
            .map { BitrateQualitySettings(bitrate: $0.0, quality: $0.1) }
            .removeDuplicates()
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] pair in
                guard let self = self, self.runtime.isRunning, !self.settings.gamingBoost else { return }
                debugLog("⚙️ Settings updated: \(pair.bitrate)Mbps, \(pair.quality)")
                self.screenCapture?.updateEncoderSettings(
                    bitrateMbps: pair.bitrate,
                    quality: pair.quality,
                    gamingBoost: false
                )
            }
            .store(in: &cancellables)

        Publishers.CombineLatest3(settings.$rotation, settings.$flipHorizontal, settings.$flipVertical)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rotation, flipHorizontal, flipVertical in
                guard let self = self else { return }
                // Published for StreamingServer's network queue, which reads it
                // in onCodecNegotiated and cannot hop to the main actor.
                self.displayTransformStore.update(
                    rotation: rotation,
                    flipHorizontal: flipHorizontal,
                    flipVertical: flipVertical
                )
                guard self.runtime.isRunning else { return }
                print("🔄 Display transform changed: \(rotation)°, h=\(flipHorizontal), v=\(flipVertical)")
                self.streamingServer?.updateDisplayTransform(rotation: rotation, flipHorizontal: flipHorizontal, flipVertical: flipVertical)
            }
            .store(in: &cancellables)

        // Propagate touch enable/disable to the streaming server and release
        // any in-flight drag or stylus stroke if touch is disabled mid-gesture.
        settings.$touchEnabled
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.streamingServer?.touchEnabled = enabled
                    if !enabled {
                        self.releaseActiveInput()
                    }
                }
            }
            .store(in: &cancellables)

        // Restart server with new auth/ADB policy when connection mode changes.
        settings.$connectionMode
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] mode in
                guard let self = self else { return }
                Task { @MainActor in
                    await self.handleConnectionModeChange(to: mode)
                }
            }
            .store(in: &cancellables)
    }

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "SideTab")
        }

        // Items are rebuilt on every open (menuNeedsUpdate) so the menu always
        // reflects live server/connection state.
        //
        // Standard system presentation, like every other menu-bar app. The
        // app runs as an accessory (main.swift), so a click opens the menu
        // under the icon without activating SideTab or switching Spaces.
        // Custom routes (activate + NSMenu.popUp) were tried on macOS 27 and
        // either switched to an empty Space or had the menu cancelled.
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem?.menu = menu
        // Dim the menu bar icon while the server is stopped — at-a-glance
        // state without opening the menu.
        runtime.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] running in
                self?.statusItem?.button?.appearsDisabled = !running
            }
            .store(in: &cancellables)
    }

    @MainActor
    @objc private func toggleServerFromMenu() {
        if runtime.isRunning || isStartingServer {
            stopServer()
        } else {
            Task { [weak self] in
                await self?.startServer()
            }
        }
    }

    @objc private func selectUSBMode() {
        settings.chooseConnectionMode(.usb)
    }

    @MainActor
    @objc private func selectWirelessMode() {
        guard chooseWirelessMode() else {
            showSettings()
            return
        }
    }

    /// Switches the selected mode only after unencrypted-transport consent
    /// exists. Without consent the current mode and any running USB session
    /// stay untouched. Returns false when consent is missing.
    @MainActor
    @discardableResult
    func chooseWirelessMode() -> Bool {
        guard settings.permitsConnection(mode: .wireless) else { return false }
        settings.chooseConnectionMode(.wireless)
        return true
    }

    func setupSettingsWindow() {
        settingsWindow = SettingsWindowController(settings: settings, runtime: runtime, performance: performance)
        // The settings window owns no status timer of its own: presenting it
        // re-arms the 2 s refresh, and detaching its hosting view on
        // close/order-out stops the timer again when the server is stopped.
        // While the server runs the timer stays armed either way (background
        // replug self-heal).
        settingsWindow?.onWindowPresented = { [weak self] in
            guard let self else { return }
            // Set synchronously to match `onWindowHidden` so rapid
            // present -> close cannot invert lock ordering.
            let sample = self.statsDeliveryState.withLock { state -> (event: StreamingServer.SessionEvent, fps: Double, bitrate: Double)? in
                state.settingsWindowVisible = true
                return state.latestSample
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.settingsWindow?.window?.isVisible == true else {
                    self.statsDeliveryState.withLock { $0.settingsWindowVisible = false }
                    self.updateStatusRefreshTimer()
                    return
                }
                if self.runtime.clientConnected, let sample,
                   self.serverEventGate.accepts(sample.event, liveServer: self.streamingServer) {
                    if self.performance.currentFPS != sample.fps {
                        self.performance.currentFPS = sample.fps
                    }
                    if self.performance.currentBitrate != sample.bitrate {
                        self.performance.currentBitrate = sample.bitrate
                    }
                }
                self.updateStatusRefreshTimer()
            }
        }
        settingsWindow?.onWindowHidden = { [weak self] in
            self?.statsDeliveryState.withLock { $0.settingsWindowVisible = false }
            Task { @MainActor [weak self] in
                self?.updateStatusRefreshTimer()
            }
        }

        settings.onWirelessConsentRevoked = { [weak self] in
            self?.handleWirelessConsentRevoked()
        }

        settings.onToggleServer = { [weak self] in
            // The `self` binding must not outlive the hop: a `guard let self`
            // in the closure body promotes a strong local and makes
            // AppDelegate → settings → onToggleServer → AppDelegate a cycle
            // that no release can break.
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.runtime.isRunning {
                    self.stopServer()
                } else {
                    await self.checkPermissions()
                    if self.runtime.hasScreenRecordingPermission {
                        await self.startServer()
                    } else {
                        self.showSettings()
                    }
                }
            }
        }

        settings.onRequestScreenRecordingPermission = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.requestScreenRecordingPermission()
            }
        }

        settings.onConnectionModeChosen = { [weak self] in
            self?.runtime.connectionNotice = nil
        }
        settings.onRepairUSBBridge = { [weak self] in
            // Same self-binding discipline as onToggleServer: hop to the main
            // actor without capturing a strong self in the stored closure.
            Task { @MainActor [weak self] in
                self?.repairUSBBridge()
            }
        }
    }

    @MainActor
    func handleWirelessConsentRevoked() {
        // Cancel before returning from the user action. Start and final
        // listener publication are main-actor confined, so no later
        // wireless bind can escape this revocation. A pending USB start
        // is not a wireless session even if settings already changed.
        if publishedServerMode == .wireless ||
            (pendingStartMode == .wireless && isStartingServer) {
            stopServer()
        }
    }

    @MainActor
    @objc func showSettings() {
        guard !isTerminating else { return }
        settingsWindow?.present()
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor [weak self] in
            // Window-present refresh: force the off-main surface probe so a
            // permission toggle made in System Settings shows up at once.
            self?.refreshStatusIndicators(forceSurfaceProbe: true)
        }
    }

    /// Adopt a freshly minted pairing token on a listener that is already up.
    /// Without this the settings window can only show the new QR after a full
    /// Stop/Start, because the listener snapshots the token at start. The
    /// Bonjour instance name is that same token, so the advertisement has to
    /// move with it; auth alone leaves discovery searching for the old name.
    @MainActor
    func adoptPairingToken(_ token: Data) {
        pairingStartupRevision &+= 1
        latestPairingToken = token
        guard let streamingServer else { return }
        switch publishedServerMode {
        case .wireless:
            streamingServer.expectedAuthToken = token
            streamingServer.refreshAdvertisedPairingService()
        case .usb:
            // USB mode never advertises or admits a stream, but it must stop
            // honouring the old token when it answers a paired tablet's Wi-Fi
            // request.
            streamingServer.usbModeWirelessToken = token
        case nil:
            // Startup is still loading; publishStreamingServer installs the
            // latest token once the server is published.
            break
        }
    }

    /// Install a startup's off-main token snapshot only while its generation
    /// still matches. The caller checks the start latch and calls this in the
    /// same MainActor publication step as adopting the server event gate.
    @MainActor
    func publishStreamingServer(
        _ server: StreamingServer, mode: ConnectionMode,
        loadedPairingToken: Data?, loadRevision: UInt64
    ) -> Bool {
        guard settings.permitsConnection(mode: mode) else { return false }
        let credential = loadRevision == pairingStartupRevision ? loadedPairingToken : latestPairingToken
        if mode == .wireless {
            guard let credential, credential.count == 32 else { return false }
            latestPairingToken = credential
            server.expectedAuthToken = credential
            server.usbModeWirelessToken = nil
        } else {
            // USB mode never admits or advertises a wireless session. It keeps
            // the token only to answer an authenticated paired tablet's Wi-Fi
            // request, and the snapshot is fenced against a reset that landed
            // while this start was loading it.
            server.expectedAuthToken = nil
            server.usbModeWirelessToken = credential
        }
        publishedServerMode = mode
        streamingServer = server
        return true
    }

    /// Refresh permission state without opening a system prompt. Screen capture
    /// permission is granted in System Settings; starting capture while the
    /// native prompt is unresolved makes ScreenCaptureKit fail and can stack a
    /// second app alert over the system dialog.
    func checkPermissions() async {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        debugLog("checkPermissions — macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")

        // Check Screen Recording permission using CoreGraphics API
        let hasScreenCapture = CGPreflightScreenCaptureAccess()
        await MainActor.run {
            runtime.hasScreenRecordingPermission = hasScreenCapture
        }
        if hasScreenCapture {
            debugLog("Screen recording permission granted (CGPreflight)")
        } else {
            debugLog("Screen recording permission not granted yet")
        }

        // Check Accessibility permission (required for touch/mouse injection)
        await checkAccessibilityPermission()
    }

    /// Request access only after an explicit user action. This keeps launch
    /// non-blocking and, unlike the old force-start path, never starts capture
    /// while macOS is still resolving its native privacy prompt.
    @MainActor
    func requestScreenRecordingPermission() async {
        let coreGraphicsGranted = CGRequestScreenCaptureAccess()
        debugLog("CoreGraphics Screen Recording request completed: \(coreGraphicsGranted ? "granted" : "not granted")")

        if !coreGraphicsGranted {
            do {
                // macOS 26's privacy pane is "Screen & System Audio Recording".
                // A single explicit ScreenCaptureKit discovery request creates
                // that newer TCC entry without constructing the virtual display,
                // server, or capture pipeline.
                _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                debugLog("ScreenCaptureKit access request completed")
            } catch {
                debugLog("ScreenCaptureKit access request did not grant access: \(error.localizedDescription)")
            }
        }

        runtime.hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        if !runtime.hasScreenRecordingPermission {
            showSettings()
        }
    }

    func checkAccessibilityPermission() async {
        let trusted = AXIsProcessTrusted()
        await MainActor.run {
            accessibilityTrusted = trusted
            runtime.hasAccessibilityPermission = trusted
            if trusted { accessibilityWarningShown = false }
        }
        if trusted {
            print("✅ Accessibility permission granted")
        } else {
            print("⚠️  Accessibility permission not granted - touch control will not work")
        }
    }

    /// Setup ADB reverse port forwarding for USB connection
    private func setupADBReverse(serial: String, ports: [UInt16]) async {
        print("🔌 Setting up ADB reverse for ports \(ports)...")
        debugLog("🔌 setupADBReverse() invoked for ports \(ports) on USB serial \(serial)...")

        let worker = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            guard let finalAdbPath = StatusDetector.adbExecutablePath() else {
                print("⚠️  ADB not found - USB connection may not work")
                return
            }
            print("📱 Found ADB at: \(finalAdbPath)")
            print("📱 Targeting USB device: \(serial)")

            // Configure both bulk video and the dedicated control channel.
            // Retry each mapping up to 3 times so USB cannot be left in a
            // half-working state after an authorization delay.
            for reversePort in ports {
                var configured = false
                for attempt in 1...3 {
                    guard !Task.isCancelled else { return }
                    let result = ADBCommandRunner.run(
                        finalAdbPath,
                        arguments: ["-s", serial, "reverse", "tcp:\(reversePort)", "tcp:\(reversePort)"]
                    )
                    let output = result?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if let result, result.succeeded {
                        print("✅ ADB reverse setup successful for \(serial): tcp:\(reversePort) -> tcp:\(reversePort)")
                        configured = true
                        break
                    }
                    if let result, result.timedOut {
                        print("⚠️  ADB reverse tcp:\(reversePort) attempt \(attempt)/3 timed out: \(output)")
                    } else {
                        print("⚠️  ADB reverse tcp:\(reversePort) attempt \(attempt)/3 failed: \(output)")
                    }

                    if attempt < 3 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                }

                if !configured {
                    print("💡 Make sure Android device is connected via USB with debugging enabled")
                    return
                }
            }
        }
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// NOT @MainActor: NSApplicationDelegate carries no NS_SWIFT_MAIN_ACTOR, so
    /// SE-0316 does not infer isolation for this class and the whole function
    /// below runs on the Swift cooperative pool. That is deliberate — the
    /// blocking `createDisplay` retry loop can take ~55 s — so every shared
    /// property is published through MainActor.run and guarded by
    /// `startGeneration` against the main-actor `stopServer()`.
    func startServer() async {
        guard let (token, startMode) = await beginStart() else {
            debugLog("startServer() ignored — already starting, running, terminating, or wireless consent absent")
            await MainActor.run {
                if !self.isTerminating, !self.settings.permitsConnection(mode: self.settings.connectionMode) {
                    self.showSettings()
                }
            }
            return
        }
        let attempt = StartAttempt()
        let hasScreenCapture = CGPreflightScreenCaptureAccess()
        await MainActor.run {
            runtime.hasScreenRecordingPermission = hasScreenCapture
        }
        debugLog("🚀 startServer() invoked. Screen Recording permission: \(hasScreenCapture)")
        guard hasScreenCapture else {
            debugLog("❌ startServer aborted: Missing Screen Recording permission")
            startGeneration.finish(token)
            await MainActor.run {
                showSettings()
            }
            return
        }

        do {
            // Snapshot all settings once on MainActor so the background start
            // never reads `@Published` storage off the main thread and stays
            // consistent if the user edits a setting during startup.
            let config = await MainActor.run { () -> (
                mode: ConnectionMode,
                requestedRefreshRate: Int,
                size: (width: Int, height: Int),
                hiDPI: Bool,
                videoPort: UInt16,
                touchEnabled: Bool,
                effectiveBitrate: Int,
                effectiveQuality: String,
                gamingBoost: Bool,
                transform: DisplayTransformStore.Transform
            ) in
                let transform = DisplayTransformStore.Transform(
                    rotation: self.settings.rotation,
                    flipHorizontal: self.settings.flipHorizontal,
                    flipVertical: self.settings.flipVertical
                )
                self.displayTransformStore.update(transform)
                return (
                    mode: startMode,
                    requestedRefreshRate: self.settings.effectiveRefreshRate,
                    size: self.settings.resolutionSize,
                    hiDPI: self.settings.hiDPI,
                    videoPort: self.settings.port,
                    touchEnabled: self.settings.touchEnabled,
                    effectiveBitrate: self.settings.effectiveBitrate,
                    effectiveQuality: self.settings.effectiveQuality,
                    gamingBoost: self.settings.gamingBoost,
                    transform: transform
                )
            }
            let sessionMode = config.mode
            guard await MainActor.run(body: {
                self.canContinueStart(token, mode: sessionMode)
            }) else {
                await rollbackStart(token: token, attempt: attempt, reason: "transport unavailable or startup cancelled")
                return
            }
            let sessionFrameRate = WirelessSessionProfile.frameRate(
                for: sessionMode,
                requested: config.requestedRefreshRate
            )
            let sessionBitrateCap = WirelessSessionProfile.bitrateCap(for: sessionMode)
            debugLog(
                "Session profile: mode=\(sessionMode.rawValue) " +
                    "frameRate=\(sessionFrameRate)" +
                    (sessionBitrateCap.map { " bitrateCap=\($0)Mbps" } ?? "")
            )

            // Create virtual display and run ADB setup in parallel
            let vdm = VirtualDisplayManager()
            attempt.virtualDisplayManager = vdm
            let size = config.size
            try vdm.createDisplay(
                width: size.width,
                height: size.height,
                refreshRate: sessionFrameRate,
                hiDPI: config.hiDPI,
                name: "SideTab"
            )

            // Disable mirror mode (may fail if already in extend mode)
            do {
                try vdm.disableMirrorMode()
            } catch {
                // Not critical - continue anyway
            }

            let publishedDisplay = await MainActor.run { () -> Bool in
                guard self.startGeneration.isCurrent(token) else { return false }
                self.virtualDisplayManager = vdm
                self.runtime.displayCreated = true
                return true
            }
            guard publishedDisplay else {
                await rollbackStart(token: token, attempt: attempt, reason: "cancelled while the display was being created")
                return
            }

            // Let the display register. The USB bridge can be repaired after
            // the Mac listeners start, without holding startup on ADB.
            try await Task.sleep(for: .milliseconds(500))

            guard startGeneration.isCurrent(token) else {
                await rollbackStart(token: token, attempt: attempt, reason: "cancelled while the display was being created")
                return
            }

            vdm.restoreDisplayPosition()

            // Verify display is registered in the system
            if !vdm.verifyDisplayRegistered() {
                debugLog("WARNING: Virtual display not found in online display list — capture may fail")
            }

            // Setup capture
            guard let displayID = vdm.displayID else {
                debugLog("❌ startServer aborted: virtual display reported no display ID")
                await rollbackStart(token: token, attempt: attempt, reason: "virtual display reported no display ID")
                return
            }
            let capture = try await ScreenCapture()
            attempt.screenCapture = capture
            let publishedCapture = await MainActor.run { () -> Bool in
                guard self.startGeneration.isCurrent(token) else { return false }
                self.screenCapture = capture
                return true
            }
            guard publishedCapture else {
                await rollbackStart(token: token, attempt: attempt, reason: "cancelled while capture was being set up")
                return
            }
            capture.onCaptureMethodChanged = { [weak self, weak capture] method in
                debugLog("Capture method: \(method)")
                Task { @MainActor [weak self, weak capture] in
                    guard let self, let capture, self.screenCapture === capture else { return }
                    self.runtime.captureMethod = method
                }
            }
            try await capture.setupForVirtualDisplay(
                displayID,
                refreshRate: sessionFrameRate,
                frameRateCap: sessionMode == .wireless ? WirelessFreshnessPolicy.targetFrameRate : nil,
                connectionMode: sessionMode
            )
            guard startGeneration.isCurrent(token) else {
                await rollbackStart(token: token, attempt: attempt, reason: "cancelled after capture setup")
                return
            }

            let videoPort = config.videoPort
            let server = StreamingServer(
                port: videoPort,
                controlPort: ControlPortResolver.effective(videoPort: videoPort)
            )
            attempt.streamingServer = server
            server.touchEnabled = config.touchEnabled
            let wirelessClientModel = OSAllocatedUnfairLock<String?>(initialState: nil)
            let pairingLoadRevision = await MainActor.run { self.pairingStartupRevision }
            // Keychain work stays off-main; publication reconciles a reset
            // that completes during or after this load.
            let hasPairedUSBClient = sessionMode == .usb && !pairedDeviceStore.all().isEmpty
            let loadedPairingToken: Data?
            if sessionMode == .wireless {
                loadedPairingToken = WirelessAuth.loadOrCreate()
            } else if hasPairedUSBClient {
                // Only a tablet that already paired can hold this token, so
                // never mint one here.
                loadedPairingToken = WirelessAuth.load()
            } else {
                loadedPairingToken = nil
            }
            if sessionMode == .wireless {
                server.onWirelessClientPaired = { [weak self, weak server] deviceName, pairingGeneration in
                    // Written synchronously before protocol startup publishes
                    // the session, so onClientConnected never depends on MainActor
                    // task ordering for this identity.
                    wirelessClientModel.withLock { $0 = deviceName }
                    // Identity is read on the server's own queue, while the
                    // handshake that produced it is still the live session.
                    guard let server else { return }
                    let event = server.currentSessionEvent()
                    Task { @MainActor [weak self, weak server] in
                        guard let self, let server,
                              self.serverEventGate.acceptsFromActiveServer(event),
                              server.isCurrentPairingGeneration(pairingGeneration) else { return }
                        self.currentWirelessDevice = deviceName
                        self.runtime.currentWirelessDevice = deviceName
                        self.pairedDeviceStore.upsert(name: deviceName, lastConnected: Date())
                    }
                }
            }
            if hasPairedUSBClient {
                // The token itself is installed by publishStreamingServer so a
                // reset during startup is not overwritten by this snapshot.
                server.onWirelessRequestInUSBMode = { [weak self, weak server] deviceName, reply in
                    Task { @MainActor [weak self, weak server] in
                        guard let self else { return reply(false) }
                        self.answerWirelessRequest(from: deviceName, server: server, reply: reply)
                    }
                }
            }
            let transform = config.transform
            server.setDisplaySize(width: size.width, height: size.height, rotation: transform.rotation, flipHorizontal: transform.flipHorizontal, flipVertical: transform.flipVertical)
            // Publish the server AND its callback authority in one main-actor
            // step, and only while this attempt still owns the start latch.
            // Publishing first and checking afterwards let a cancelled attempt
            // overwrite a newer start's server, after which its own rollback
            // cleared the live session's pointer and retired its gate.
            let published = await MainActor.run { () -> Bool in
                guard self.canContinueStart(token, mode: sessionMode),
                      self.publishStreamingServer(server, mode: sessionMode,
                                                  loadedPairingToken: loadedPairingToken,
                                                  loadRevision: pairingLoadRevision) else { return false }
                capture.onDisplaySleepChanged = { [weak self, weak server, weak capture] sleeping in
                    guard let self, let server, let capture,
                          self.streamingServer === server, self.screenCapture === capture else { return }
                    server.setDisplaySleeping(sleeping)
                    if sleeping { self.releaseActiveInput() }
                }
                server.setDisplaySleeping(capture.displaySleeping)
                self.serverEventGate.adopt(server)
                return true
            }
            guard published else {
                await rollbackStart(token: token, attempt: attempt, reason: "cancelled after the server was created")
                return
            }
            server.onVideoListenerFailure = { [weak self, weak server] error in
                Task { @MainActor [weak self, weak server] in
                    guard let self, let server, self.streamingServer === server else { return }
                    self.stopServer()
                    if let window = self.settingsWindow?.window, window.isVisible {
                        let alert = NSAlert()
                        alert.messageText = "Failed to Start Server"
                        alert.informativeText = error.localizedDescription
                        alert.alertStyle = .critical
                        alert.beginSheetModal(for: window)
                    }
                }
            }
            // Main-actor hop: these callbacks are invoked from StreamingServer's
            // networkQueue, where releaseStylusIfNeeded() would post a mouse-up
            // for a pen stroke that handleStylus is still driving on the main
            // thread.
            server.onClientConnected = { [weak self, weak capture, weak server] event in
                Task { @MainActor [weak self, weak capture, weak server] in
                    guard let self = self else { return }
                    guard self.serverEventGate.accepts(event, liveServer: self.streamingServer) else { return }
                    // If the no-client idle policy paused capture, resume it at
                    // the connection boundary instead of waiting for the next
                    // monitor tick. The cached replay/keyframe then has a live
                    // pipeline.
                    if let capture, self.screenCapture === capture {
                        self.idleSleepMonitor?.noteClientConnected()
                        capture.resumeFromIdle()
                        capture.requestKeyframeOrReplayCachedFrame(force: true)
                    }
                    // Re-apply the persisted menu-bar value after the Android
                    // client has joined; StreamingServer queues it until BRIGHT
                    // capability negotiation completes.
                    self.nativeBrightness?.pushCurrent()
                    let activeVideoPort = Int(server?.videoPortNumber ?? videoPort)
                    let activeControlPort = Int(
                        server?.controlPortNumber ?? ControlPortResolver.effective(videoPort: videoPort)
                    )
                    self.nightShiftMirror.clientConnected(
                        connectionMode: sessionMode,
                        wirelessDeviceModel: wirelessClientModel.withLock { $0 },
                        wirelessClientHost: event.clientHost,
                        usbVideoPort: activeVideoPort,
                        usbControlPort: activeControlPort,
                        sessionGeneration: event.sessionGeneration
                    )
                    self.runtime.clientConnected = true
                    self.usbPresenceSession = sessionMode == .usb ? event : nil
                    self.usbPresencePolicy = USBPhysicalPresencePolicy()
                    self.lastUSBPresenceProbe = nil
                    self.lastRegistryProbeAt = nil
                    self.lastUSBControlRepair = nil
                    self.usbReplugDetectionArmed = false
                    self.usbReplugRecoveryUntil = nil
                    self.updateStatusRefreshTimer()
                    if sessionMode == .usb, let server {
                        self.probeUSBPhysicalPresenceIfDue(server: server)
                    }
                }
            }
            // Runs synchronously on the server's network queue BEFORE the
            // display config is sent, so the config below carries the right
            // dimensions for the negotiated codec. Nothing here may hop to the
            // main actor: the transform comes from the lock-guarded store
            // instead of `settings`, which the rotation sink writes on main.
            server.onCodecNegotiated = { [weak self, weak capture, weak server] codec in
                guard let self = self, let capture = capture, let server = server else { return }
                capture.negotiate(codec: codec, clientLimit: server.clientDecodeLimits)
                let enc = capture.encodeSize(for: codec)
                let transform = self.displayTransformStore.snapshot
                server.setDisplaySize(width: enc.width, height: enc.height, rotation: transform.rotation, flipHorizontal: transform.flipHorizontal, flipVertical: transform.flipVertical)
            }
            server.onKeyframeRequested = { [weak capture] force in
                capture?.requestKeyframeOrReplayCachedFrame(force: force)
            }

            server.onClientDisconnected = { [weak self] event, reason in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    guard self.serverEventGate.accepts(event, liveServer: self.streamingServer) else { return }
                    self.releaseActiveInput()
                    // Event-driven idle pause: arm the one-shot grace timer
                    // now instead of polling for the disconnect every 2 s.
                    self.idleSleepMonitor?.noteClientDisconnected()
                    self.nightShiftMirror.clientDisconnected(sessionGeneration: event.sessionGeneration)
                    self.usbPresenceSession = nil
                    self.runtime.clientConnected = false
                    // Old news once the session it explained is over.
                    self.runtime.connectionNotice = nil
                    self.statsDeliveryState.withLock { $0.latestSample = nil }
                    if sessionMode == .usb {
                        self.usbReplugDetectionArmed = self.usbPresencePolicy.boundRegistryID != nil
                        self.beginUSBDisconnectRecovery()
                    }
                    // Final lastConnected snapshot at the disconnect moment.
                    self.persistWirelessDeviceDisconnect()
                    if sessionMode == .usb || reason == .timedOut {
                        // Stop unused capture. The listeners let the tablet
                        // recover even after its original session timed out.
                        self.screenCapture?.pauseForIdle()
                        self.performance.currentFPS = 0
                        self.performance.currentBitrate = 0
                    }
                }
            }

            server.onTouchEvent = { [weak self] x, y, action, pointerCount, x2, y2 in
                self?.handleTouch(x: x, y: y, action: action, pointerCount: pointerCount, x2: x2, y2: y2)
            }
            server.onStylusEvent = { [weak self] event in
                self?.handleStylus(event)
            }

            server.onStats = { [weak self] event, fps, mbps in
                guard let self else { return }
                // Gate + coalesce off-main: record the rounded sample under a
                // leaf lock and skip the 1 Hz MainActor hop completely while
                // the settings window is hidden. Opening Settings reads the
                // latest sample immediately and validates its session event.
                let roundedFPS = Self.roundedPerformanceValue(fps)
                let roundedBitrate = Self.roundedPerformanceValue(mbps)
                let shouldPublish = self.statsDeliveryState.withLock { state -> Bool in
                    state.latestSample = (event, roundedFPS, roundedBitrate)
                    return state.settingsWindowVisible
                }
                guard shouldPublish else { return }
                // Metrics are per-session. A sample already counted for a
                // retired server — or for the session that has since ended or
                // been replaced — must not overwrite the live numbers.
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    guard self.serverEventGate.accepts(event, liveServer: self.streamingServer) else { return }
                    guard self.settingsWindow?.window?.isVisible == true else {
                        self.statsDeliveryState.withLock { $0.settingsWindowVisible = false }
                        return
                    }
                    if self.performance.currentFPS != roundedFPS {
                        self.performance.currentFPS = roundedFPS
                    }
                    if self.performance.currentBitrate != roundedBitrate {
                        self.performance.currentBitrate = roundedBitrate
                    }
                }
            }

            // Brightness bridge (experiment-gated): translate BetterDisplay's
            // software-brightness intent for this virtual display into BRIGHT
            // commands on the control channel (client applies real backlight).
            if UserDefaults.standard.bool(forKey: "SideScreen_exp_brightness") {
                await MainActor.run {
                    let monitor = BrightnessMonitor()
                    monitor.onBrightness = { [weak self, weak server] level in
                        if let native = self?.nativeBrightness {
                            native.setLevel(level)
                        } else {
                            server?.sendBrightness(level)
                        }
                    }
                    // start() adds a 3 Hz timer to the main run loop, which is
                    // not thread-safe and does not wake the loop by itself.
                    monitor.start()
                    self.brightnessMonitor = monitor
                    attempt.brightnessMonitor = monitor
                }
                debugLog("Brightness bridge ENABLED (SideScreen_exp_brightness)")
            } else {
                debugLog("Brightness bridge disabled (knob unset)")
            }

            // Idle sleep: when no client is connected for the grace window,
            // pause capture+encode in either transport mode. Resume on client
            // connect and replay the cached frame while SCStream wakes up.
            let idleSleepKey = "SideScreen_exp_idleSleep"
            let idleSleepEnabled = UserDefaults.standard.object(forKey: idleSleepKey) == nil
                || UserDefaults.standard.bool(forKey: idleSleepKey)
            if idleSleepEnabled {
                let secs = UserDefaults.standard.integer(forKey: "SideScreen_exp_idleSleepSecs")
                let grace = secs > 0 ? Double(secs) : 15.0
                let pause: () -> Void = { [weak capture] in capture?.pauseForIdle() }
                let resume: () -> Void = { [weak capture] in
                    capture?.resumeFromIdle()
                    capture?.requestKeyframeOrReplayCachedFrame(force: true)
                }
                await MainActor.run {
                    let monitor = IdleSleepMonitor(
                        isClientConnected: { [weak self] in self?.runtime.clientConnected ?? false },
                        pause: pause,
                        resume: resume,
                        graceSecs: grace
                    )
                    monitor.start()
                    self.idleSleepMonitor = monitor
                    attempt.idleSleepMonitor = monitor
                }
                debugLog("Idle-sleep monitor ENABLED (grace \(grace)s, all transports)")
            } else {
                debugLog("Idle-sleep monitor disabled (SideScreen_exp_idleSleep=false)")
            }

            guard startGeneration.isCurrent(token) else {
                await rollbackStart(token: token, attempt: attempt, reason: "cancelled before the session went live")
                return
            }

            // Wire capture callbacks (including onOversizedFrame) before
            // starting the listener so networkQueue never observes partial setup.
            capture.startStreaming(
                to: server,
                bitrateMbps: config.effectiveBitrate,
                quality: config.effectiveQuality,
                gamingBoost: config.gamingBoost,
                frameRate: sessionFrameRate,
                bitrateCapMbps: sessionBitrateCap,
                frameRateCap: sessionMode == .wireless ? WirelessFreshnessPolicy.targetFrameRate : nil,
                connectionMode: sessionMode
            )
            // Commit in one main-actor step: a stop that landed while the
            // session was being wired is detected here instead of publishing
            // isRunning for a pipeline that was just torn down.
            let committed = await MainActor.run { () -> Bool in
                guard self.canContinueStart(token, mode: sessionMode),
                      self.streamingServer === server else { return false }
                // Serialize the actual listener creation with consent
                // revocation and stop, not only the preceding configuration.
                guard server.start(wireless: sessionMode == .wireless,
                                   allowUnencryptedWireless: self.settings.allowsUnencryptedWireless) else { return false }
                runtime.isRunning = true
                // A running server earns its status timer even with the
                // settings window hidden (background replug self-heal).
                self.updateStatusRefreshTimer()
                if sessionMode == .usb {
                    self.lastBackgroundStatusRefreshNs = 0
                    self.refreshStatusIndicators()
                }
                // Release the latch in the same step that publishes isRunning.
                // An unstructured reset task is enqueued after the caller's
                // continuation, and a connection-mode change landing in that
                // window ran stopServer() and was then rejected as "already
                // starting" — leaving the app stopped with no error.
                self.startGeneration.finish(token)
                return true
            }
            guard committed else {
                await rollbackStart(token: token, attempt: attempt, reason: "stopped while the session was going live")
                return
            }

            print("✅ Server started on port \(videoPort)")
        } catch {
            print("❌ Failed to start: \(error)")
            let errorDescription = error.localizedDescription
            let permissionDenied = !CGPreflightScreenCaptureAccess()
                || errorDescription.localizedCaseInsensitiveContains("TCC")
                || errorDescription.localizedCaseInsensitiveContains("declined")
                || errorDescription.localizedCaseInsensitiveContains("not authorized")
            await MainActor.run {
                // A throw after the display was created used to leave the
                // VirtualDisplayManager live and registered, the capture object
                // half-built, and the stale manager's screen-parameters observer
                // still re-arranging display origins.
                let isCurrent = self.startGeneration.isCurrent(token)
                self.tearDown(attempt, clearingSettings: isCurrent)
                self.startGeneration.finish(token)
                guard isCurrent else { return }

                if permissionDenied {
                    // TCC denial belongs in the existing inline permission card.
                    // Do not stack a blocking app alert over macOS's own prompt.
                    runtime.hasScreenRecordingPermission = false
                    showSettings()
                } else {
                    let alert = NSAlert()
                    alert.messageText = "Failed to Start Server"
                    alert.informativeText = errorDescription
                    alert.alertStyle = .critical
                    alert.runModal()
                }
            }
        }
    }

    /// Claim the start latch. Main-actor: the latch and `runtime.isRunning`
    /// have to be read together.
    @MainActor
    func beginStart() -> (StartGeneration.Token, ConnectionMode)? {
        guard !isTerminating, !isStartingServer, !runtime.isRunning else { return nil }
        let mode = settings.connectionMode
        guard settings.permitsConnection(mode: mode), let token = startGeneration.begin() else { return nil }
        pendingStartMode = mode
        return (token, mode)
    }

    @MainActor
    func canContinueStart(_ token: StartGeneration.Token, mode: ConnectionMode) -> Bool {
        startGeneration.isCurrent(token) && settings.connectionMode == mode &&
            settings.permitsConnection(mode: mode)
    }

    /// Undo one start attempt and release the latch in a single main-actor
    /// step. A cancelled token is already owned by nobody, so `finish` is a
    /// no-op for it and the rollback cannot release a newer start's latch.
    private func rollbackStart(token: StartGeneration.Token, attempt: StartAttempt, reason: String) async {
        debugLog("⚠️ startServer() rolling back: \(reason)")
        // A newer attempt that has already gone live owns the running state now:
        // this attempt tears down only what it built, and must not report the
        // app as stopped.
        await MainActor.run {
            self.tearDown(attempt, clearingSettings: !self.startGeneration.isSuperseded(token))
            self.startGeneration.finish(token)
        }
    }

    /// Idempotent teardown of a single start attempt, on the main actor
    /// (StreamingServer.stop() drains its own queues with `sync` and must never
    /// be called from one of them). An AppDelegate property is only cleared
    /// while it still holds THIS attempt's object, so a late rollback cannot
    /// destroy a session a newer start already published.
    @MainActor
    private func tearDown(_ attempt: StartAttempt, clearingSettings: Bool = true) {
        attempt.idleSleepMonitor?.stop()
        attempt.brightnessMonitor?.stop()
        attempt.screenCapture?.stopStreaming()
        attempt.streamingServer?.stop()
        attempt.virtualDisplayManager?.destroyDisplay()

        if idleSleepMonitor === attempt.idleSleepMonitor { idleSleepMonitor = nil }
        if brightnessMonitor === attempt.brightnessMonitor { brightnessMonitor = nil }
        if screenCapture === attempt.screenCapture { screenCapture = nil }
        if streamingServer === attempt.streamingServer {
            streamingServer = nil
            publishedServerMode = nil
            // Retire this server's callback authority. A frame-queue stat
            // sample or a network-queue timeout already enqueued for it must
            // not be able to publish into whatever starts next.
            serverEventGate.retire(attempt.streamingServer)
        }
        if virtualDisplayManager === attempt.virtualDisplayManager { virtualDisplayManager = nil }

        guard clearingSettings else { return }
        cancelADBReverseRepair()
        statusRefreshGeneration &+= 1
        statusRefreshInFlight = false
        statusRefreshStartedAt = nil
        registryProbeGeneration &+= 1
        registryProbeInFlight = false
        registryProbeStartedAt = nil
        replugProbeGeneration &+= 1
        replugProbeInFlight = false
        replugProbeStartedAt = nil
        statsDeliveryState.withLock { $0.latestSample = nil }
        usbPresenceSession = nil
        usbPresenceProbeInFlight = nil
        usbPresencePolicy = USBPhysicalPresencePolicy()
        lastUSBPresenceProbe = nil
        lastRegistryProbeAt = nil
        lastUSBControlRepair = nil
        usbReplugDetectionArmed = false
        usbReplugRecoveryUntil = nil
        releaseActiveInput()
        nightShiftMirror.releaseNow()
        runtime.isRunning = false
        runtime.displayCreated = false
        runtime.clientConnected = false
        performance.currentFPS = 0
        performance.currentBitrate = 0
        persistWirelessDeviceDisconnect()
        // Session over: cached display bounds and (when the settings window
        // is hidden) the status timer both end here.
        displayBoundsCache.invalidate()
        updateStatusRefreshTimer()
    }

    /// StreamingServer.stop() does not report onClientDisconnected, so a quit,
    /// a connection-mode switch or a failed start has to take the final
    /// lastConnected snapshot itself.
    @MainActor
    private func persistWirelessDeviceDisconnect() {
        guard let name = currentWirelessDevice else { return }
        // A still-live connection may outlast Reset Token or Forget.
        // Recording its disconnect must not restore an erased pairing row.
        pairedDeviceStore.recordDisconnect(name: name, lastConnected: Date())
        currentWirelessDevice = nil
        runtime.currentWirelessDevice = nil
    }

    /// Main actor: StreamingServer.stop() `sync`s onto networkQueue,
    /// controlQueue, frameQueue and receiveQueue, so it must not be called from
    /// inside one of them, and the run-loop monitors it stops are main-owned.
    @MainActor
    func stopServer() {
        // Cancel an in-flight start (its display-creation window is ~55 s) and
        // free the latch so the next Start click is accepted immediately.
        startGeneration.cancel()
        // Save display position before destroying
        virtualDisplayManager?.saveDisplayPosition()
        tearDown(StartAttempt(
            virtualDisplayManager: virtualDisplayManager,
            screenCapture: screenCapture,
            streamingServer: streamingServer,
            idleSleepMonitor: idleSleepMonitor,
            brightnessMonitor: brightnessMonitor
        ))

        print("⏹️ Server stopped")
    }

    // MARK: - Gesture Properties

    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var accessibilityWarningShown = false
    private var gestureState: GestureState = .idle
    private var lastTouchTime: UInt64 = 0
    private var handledTouchCount = 0
    private var lastHandledTouchNs: UInt64 = 0
    private var maxHandledTouchGapMs = 0.0

    // Touch tracking
    private var touchStartPosition: CGPoint = .zero
    private var touchLastPosition: CGPoint = .zero
    private var touchStartTime: UInt64 = 0
    private var touchLastMoveTime: UInt64 = 0
    private var lastScrollDeltaX: CGFloat = 0
    private var lastScrollDeltaY: CGFloat = 0
    // Direct S Pen stroke state. Pen contact deliberately bypasses the
    // touch gesture classifier so a fast first stroke cannot become a scroll.
    private var stylusIsDown = false

    // Double tap tracking
    private var lastTapTime: UInt64 = 0
    private var lastTapPosition: CGPoint = .zero

    // Long press timer
    private var longPressTimer: DispatchWorkItem?

    // 2-finger tracking
    private var initialPinchDistance: CGFloat = 0
    private var lastPinchDistance: CGFloat = 0

    // Momentum scrolling
    private var momentumTimer: Timer?
    private var momentumVelocityX: CGFloat = 0
    private var momentumVelocityY: CGFloat = 0
    private var momentumAccumX: CGFloat = 0
    private var momentumAccumY: CGFloat = 0
    private var lastMomentumPosition: CGPoint = .zero

    /// Fast cached Accessibility trust check. Only invokes TCC IPC when not yet
    /// known trusted, keeping the 120–240 Hz input hot path IPC-free.
    private func isAccessibilityTrustedForInput() -> Bool {
        if accessibilityTrusted { return true }
        let trusted = AXIsProcessTrusted()
        if trusted {
            accessibilityTrusted = true
            accessibilityWarningShown = false
            Task { @MainActor [weak self] in
                self?.runtime.hasAccessibilityPermission = true
            }
        }
        return trusted
    }

    /// Performance stats publish at 0.1 resolution: finer digits churn
    /// SwiftUI without ever being readable at menu-bar size.
    static func roundedPerformanceValue(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// Display bounds via the per-session cache instead of a WindowServer
    /// IPC on every touch/stylus event (120–240 Hz while a finger is down).
    private func cachedDisplayBounds(for displayID: CGDirectDisplayID) -> CGRect {
        displayBoundsCache.bounds(for: displayID)
    }

    // MARK: - Touch Entry Point

    func handleTouch(x: Float, y: Float, action: Int, pointerCount: Int = 1, x2: Float = 0, y2: Float = 0) {
        guard settings.touchEnabled, !stylusIsDown else { return }

        let handledAt = DispatchTime.now().uptimeNanoseconds
        if action == 0 {
            handledTouchCount = 0
            lastHandledTouchNs = handledAt
            maxHandledTouchGapMs = 0
        } else if lastHandledTouchNs > 0 {
            let gapMs = Double(handledAt - lastHandledTouchNs) / 1_000_000.0
            maxHandledTouchGapMs = max(maxHandledTouchGapMs, gapMs)
            lastHandledTouchNs = handledAt
        }
        handledTouchCount += 1
        if handledTouchCount % 120 == 0 {
            debugLog(String(format: "TOUCH handled: count=%d maxGap=%.2fms", handledTouchCount, maxHandledTouchGapMs))
            maxHandledTouchGapMs = 0
        }

        if !isAccessibilityTrustedForInput() {
            if !accessibilityWarningShown {
                accessibilityWarningShown = true
                print("⚠️  Accessibility not granted - touch ignored")
                Task { @MainActor in
                    runtime.hasAccessibilityPermission = false
                }
            }
            return
        }

        guard let displayID = virtualDisplayManager?.displayID else { return }
        let bounds = cachedDisplayBounds(for: displayID)
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return }

        let p1 = CGPoint(
            x: bounds.origin.x + CGFloat(x.clampedUnit) * bounds.width,
            y: bounds.origin.y + CGFloat(y.clampedUnit) * bounds.height
        )
        let p2 = CGPoint(
            x: bounds.origin.x + CGFloat(x2.clampedUnit) * bounds.width,
            y: bounds.origin.y + CGFloat(y2.clampedUnit) * bounds.height
        )

        if pointerCount >= 2 {
            handleTwoFingerTouch(p1: p1, p2: p2, action: action)
        } else {
            handleOneFingerTouch(at: p1, action: action)
        }
    }

    // MARK: - S Pen Entry Point

    /// Handle a negotiated Android stylus packet as a direct mouse/tablet
    /// stroke. Generic touch uses a tap/scroll/long-press classifier; using it
    /// for a pen would turn the first quick stroke into a scroll. CoreGraphics
    /// documents mouse pressure as the path for tablet pens mimicking a mouse,
    /// so the pressure value is preserved on every event.
    func handleStylus(_ event: StylusEvent) {
        guard settings.touchEnabled else { return }

        if !isAccessibilityTrustedForInput() {
            if !accessibilityWarningShown {
                accessibilityWarningShown = true
                print("⚠️  Accessibility not granted - S Pen input ignored")
                Task { @MainActor in
                    runtime.hasAccessibilityPermission = false
                }
            }
            return
        }

        guard let displayID = virtualDisplayManager?.displayID else { return }
        let bounds = cachedDisplayBounds(for: displayID)
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return }
        let point = CGPoint(
            x: bounds.origin.x + CGFloat(event.x.clampedUnit) * bounds.width,
            y: bounds.origin.y + CGFloat(event.y.clampedUnit) * bounds.height
        )

        switch event.action {
        case 0: // Down
            // Finish any touch drag before taking ownership of the pointer.
            if gestureState == .dragging {
                injectMouseUp(at: touchLastPosition)
            }
            cancelLongPressTimer()
            stopMomentumScroll()
            gestureState = .idle
            stylusIsDown = true
            stylusLastPosition = point
            stylusUsesRightButton = (event.buttonState & Self.stylusSecondaryButtonMask) != 0
            injectStylusMouseDown(at: point, pressure: event.pressure, tilt: event.tilt, orientation: event.orientation)
            debugLog(String(format: "S PEN down x=%.3f y=%.3f pressure=%.3f tilt=%.3f", event.x, event.y, event.pressure, event.tilt))

        case 1: // Move
            if stylusIsDown {
                stylusLastPosition = point
                injectStylusMouseDragged(to: point, pressure: event.pressure, tilt: event.tilt, orientation: event.orientation)
            } else {
                // Recover gracefully if a contact move arrives after the
                // initial packet was lost; moving the cursor does not
                // synthesize a click.
                moveCursor(to: point)
            }

        case 2: // Up/cancel
            if stylusIsDown {
                stylusLastPosition = point
                injectStylusMouseUp(at: point)
                stylusIsDown = false
                stylusUsesRightButton = false
                debugLog("S PEN up")
            }

        case 3: // Hover
            if !stylusIsDown {
                moveCursor(to: point)
            }

        default:
            break
        }
    }

    private var stylusLastPosition: CGPoint = .zero
    private var stylusUsesRightButton = false

    private static let stylusSecondaryButtonMask: UInt32 = 1 << 6 // Android BUTTON_STYLUS_SECONDARY

    /// Main actor: it mutates the stylus fields that handleStylus drives and
    /// posts a mouse-up for the pending stroke.
    @MainActor
    private func releaseStylusIfNeeded() {
        guard stylusIsDown else { return }
        injectStylusMouseUp(at: stylusLastPosition)
        stylusIsDown = false
        stylusUsesRightButton = false
        debugLog("S PEN released during connection/server cleanup")
    }

    @MainActor
    private func releaseActiveInput() {
        releaseStylusIfNeeded()
        cancelLongPressTimer()
        stopMomentumScroll()
        if gestureState == .dragging { injectMouseUp(at: touchLastPosition) }
        gestureState = .idle
        lastTapTime = 0
    }

    private func injectStylusMouseDown(at point: CGPoint, pressure: Float, tilt: Float, orientation: Float) {
        let mouseType: CGEventType = stylusUsesRightButton ? .rightMouseDown : .leftMouseDown
        let button: CGMouseButton = stylusUsesRightButton ? .right : .left
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: mouseType, mouseCursorPosition: point, mouseButton: button) {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            applyStylusMetadata(to: event, pressure: pressure, tilt: tilt, orientation: orientation)
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectStylusMouseDragged(to point: CGPoint, pressure: Float, tilt: Float, orientation: Float) {
        let mouseType: CGEventType = stylusUsesRightButton ? .rightMouseDragged : .leftMouseDragged
        let button: CGMouseButton = stylusUsesRightButton ? .right : .left
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: mouseType, mouseCursorPosition: point, mouseButton: button) {
            applyStylusMetadata(to: event, pressure: pressure, tilt: tilt, orientation: orientation)
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectStylusMouseUp(at point: CGPoint) {
        let mouseType: CGEventType = stylusUsesRightButton ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = stylusUsesRightButton ? .right : .left
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: mouseType, mouseCursorPosition: point, mouseButton: button) {
            applyStylusMetadata(to: event, pressure: 0, tilt: 0, orientation: 0)
            event.post(tap: .cghidEventTap)
        }
    }

    private func applyStylusMetadata(to event: CGEvent, pressure: Float, tilt: Float, orientation: Float) {
        // CoreGraphics documents subtype TabletPoint plus these fields as the
        // supported path for tablet pens that mimic a mouse. Android reports
        // tilt as an angle from perpendicular; project it into the two
        // normalized CoreGraphics tilt axes using the pen orientation.
        event.setIntegerValueField(.mouseEventSubtype, value: 1) // kCGEventMouseSubtypeTabletPoint
        let normalizedPressure = pressure.clampedUnit
        event.setDoubleValueField(.mouseEventPressure, value: Double(normalizedPressure))
        event.setDoubleValueField(.tabletEventPointPressure, value: Double(normalizedPressure))

        let normalizedTilt = (tilt / (.pi / 2)).clampedUnit
        let angleRadians = Double(orientation.isFinite ? orientation : 0)
        event.setDoubleValueField(.tabletEventTiltX, value: sin(angleRadians) * Double(normalizedTilt))
        event.setDoubleValueField(.tabletEventTiltY, value: cos(angleRadians) * Double(normalizedTilt))
        // CoreGraphics `.tabletEventRotation` expects degrees, while Android
        // MotionEvent.AXIS_ORIENTATION reports radians.
        event.setDoubleValueField(.tabletEventRotation, value: angleRadians * 180.0 / .pi)
    }

    // MARK: - 1-Finger Gesture State Machine

    private func handleOneFingerTouch(at point: CGPoint, action: Int) {
        switch action {
        case 0: oneFingerDown(at: point)
        case 1: oneFingerMove(to: point)
        case 2: oneFingerUp(at: point)
        default: break
        }
    }

    private func oneFingerDown(at point: CGPoint) {
        stopMomentumScroll()
        cancelLongPressTimer()

        touchStartPosition = point
        touchLastPosition = point
        touchStartTime = DispatchTime.now().uptimeNanoseconds
        touchLastMoveTime = touchStartTime
        gestureState = .pending

        // Move cursor to touch position (absolute)
        moveCursor(to: point)

        // Start long press timer
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.gestureState == .pending else { return }
            self.gestureState = .longPressReady
        }
        longPressTimer = timer
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .nanoseconds(Int(GestureThresholds.longPressTime)),
            execute: timer
        )
    }

    private func oneFingerMove(to point: CGPoint) {
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastTouchTime < GestureThresholds.minTouchInterval { return }
        lastTouchTime = now

        let deltaX = point.x - touchLastPosition.x
        let deltaY = point.y - touchLastPosition.y
        let totalDistance = hypot(point.x - touchStartPosition.x, point.y - touchStartPosition.y)

        switch gestureState {
        case .pending:
            if totalDistance > GestureThresholds.tapMaxDistance {
                cancelLongPressTimer()
                gestureState = .scrolling
                let sx = deltaX * GestureThresholds.scrollSensitivity
                let sy = deltaY * GestureThresholds.scrollSensitivity
                injectScrollEvent(deltaX: sx, deltaY: sy, at: point)
                lastScrollDeltaX = sx
                lastScrollDeltaY = sy
            }

        case .longPressReady:
            if totalDistance > GestureThresholds.tapMaxDistance {
                // Long press + drag → left mouse drag
                gestureState = .dragging
                injectMouseDown(at: touchStartPosition)
                injectMouseDragged(to: point)
            }

        case .scrolling:
            let sx = deltaX * GestureThresholds.scrollSensitivity
            let sy = deltaY * GestureThresholds.scrollSensitivity
            injectScrollEvent(deltaX: sx, deltaY: sy, at: point)
            let timeDelta = now - touchLastMoveTime
            if timeDelta > 0 && timeDelta < 100_000_000 {
                lastScrollDeltaX = sx
                lastScrollDeltaY = sy
            }

        case .dragging:
            injectMouseDragged(to: point)

        default:
            break
        }

        touchLastPosition = point
        touchLastMoveTime = now
    }

    private func oneFingerUp(at point: CGPoint) {
        cancelLongPressTimer()
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now - touchStartTime
        let distance = hypot(point.x - touchStartPosition.x, point.y - touchStartPosition.y)

        switch gestureState {
        case .pending:
            // Quick release, no movement → tap or double tap
            if distance < GestureThresholds.tapMaxDistance && elapsed < GestureThresholds.tapMaxTime {
                // Check double tap
                let timeSinceLastTap = now - lastTapTime
                let distFromLastTap = hypot(point.x - lastTapPosition.x, point.y - lastTapPosition.y)

                if timeSinceLastTap < GestureThresholds.doubleTapMaxTime
                    && distFromLastTap < GestureThresholds.doubleTapMaxDistance {
                    performDoubleClick(at: point)
                    lastTapTime = 0  // Reset so triple tap doesn't trigger
                } else {
                    performClick(at: point)
                    lastTapTime = now
                    lastTapPosition = point
                }
            }

        case .longPressReady:
            // Held long but didn't drag → right click
            performRightClick(at: point)

        case .scrolling:
            // Check momentum
            let timeSinceLastMove = now - touchLastMoveTime
            if timeSinceLastMove < 50_000_000 {
                let threshold: CGFloat = 2.0
                if abs(lastScrollDeltaX) > threshold || abs(lastScrollDeltaY) > threshold {
                    startMomentumScroll(
                        velocityX: lastScrollDeltaX * 6.0,
                        velocityY: lastScrollDeltaY * 6.0,
                        at: point
                    )
                }
            }

        case .dragging:
            injectMouseUp(at: point)

        default:
            break
        }

        gestureState = .idle
    }

    // MARK: - 2-Finger Gestures

    private func handleTwoFingerTouch(p1: CGPoint, p2: CGPoint, action: Int) {
        let distance = hypot(p2.x - p1.x, p2.y - p1.y)
        let midpoint = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)

        switch action {
        case 0: // Down
            if gestureState == .dragging {
                injectMouseUp(at: touchLastPosition)
            }
            cancelLongPressTimer()
            stopMomentumScroll()
            gestureState = .idle  // Reset so 2-finger detection starts fresh
            initialPinchDistance = distance
            lastPinchDistance = distance
            touchStartPosition = midpoint
            touchLastPosition = midpoint

        case 1: // Move
            let distanceChange = abs(distance - initialPinchDistance)
            let totalMidDelta = hypot(midpoint.x - touchStartPosition.x, midpoint.y - touchStartPosition.y)

            // Determine mode if not yet decided
            if gestureState != .twoFingerScroll && gestureState != .pinching {
                if distanceChange > GestureThresholds.pinchMinDistance {
                    gestureState = .pinching
                } else if totalMidDelta > GestureThresholds.tapMaxDistance {
                    gestureState = .twoFingerScroll
                }
            }

            switch gestureState {
            case .twoFingerScroll:
                let dx = (midpoint.x - touchLastPosition.x) * GestureThresholds.scrollSensitivity
                let dy = (midpoint.y - touchLastPosition.y) * GestureThresholds.scrollSensitivity
                injectScrollEvent(deltaX: dx, deltaY: dy, at: midpoint)

            case .pinching:
                let scaleDelta = distance - lastPinchDistance
                // Cmd + scroll = zoom in most Mac apps
                let zoomAmount = Int32(scaleDelta * 0.5)
                if zoomAmount != 0 {
                    injectZoomEvent(delta: zoomAmount, at: midpoint)
                }
                lastPinchDistance = distance

            default:
                break
            }

            touchLastPosition = midpoint

        case 2: // Up
            gestureState = .idle
            // Reset 1-finger tracking so leftover moves don't trigger scroll
            touchStartPosition = .zero
            touchLastPosition = .zero

        default:
            break
        }
    }

    // MARK: - Event Injection

    private func moveCursor(to point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func performClick(at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.post(tap: .cghidEventTap)
        }
    }

    private func performDoubleClick(at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: 2)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: 2)
            up.post(tap: .cghidEventTap)
        }
    }

    private func performRightClick(at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) {
            up.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseDown(at point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseDragged(to point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseUp(at point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectScrollEvent(deltaX: CGFloat, deltaY: CGFloat, at position: CGPoint) {
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        ) else { return }
        scrollEvent.location = position
        scrollEvent.post(tap: .cghidEventTap)
    }

    private func injectZoomEvent(delta: Int32, at position: CGPoint) {
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        scrollEvent.location = position
        // Set Cmd flag for zoom
        scrollEvent.flags = .maskCommand
        scrollEvent.post(tap: .cghidEventTap)
    }

    // MARK: - Long Press Timer

    private func cancelLongPressTimer() {
        longPressTimer?.cancel()
        longPressTimer = nil
    }

    // MARK: - Momentum Scrolling

    private func startMomentumScroll(velocityX: CGFloat, velocityY: CGFloat, at position: CGPoint) {
        stopMomentumScroll()
        momentumVelocityX = velocityX
        momentumVelocityY = velocityY
        momentumAccumX = 0
        momentumAccumY = 0
        lastMomentumPosition = position
        momentumTimer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { [weak self] _ in
            self?.momentumTick()
        }
        momentumTimer?.tolerance = 0.004
    }

    private func momentumTick() {
        let decay: CGFloat = 0.92
        let minVelocity: CGFloat = 0.5

        if abs(momentumVelocityX) < minVelocity && abs(momentumVelocityY) < minVelocity {
            stopMomentumScroll()
            return
        }

        momentumAccumX += momentumVelocityX
        momentumAccumY += momentumVelocityY
        let stepX = momentumAccumX.rounded(.towardZero)
        let stepY = momentumAccumY.rounded(.towardZero)
        if stepX != 0 || stepY != 0 {
            injectScrollEvent(deltaX: stepX, deltaY: stepY, at: lastMomentumPosition)
            momentumAccumX -= stepX
            momentumAccumY -= stepY
        }
        momentumVelocityX *= decay
        momentumVelocityY *= decay
    }

    private func stopMomentumScroll() {
        momentumTimer?.invalidate()
        momentumTimer = nil
        momentumVelocityX = 0
        momentumVelocityY = 0
        momentumAccumX = 0
        momentumAccumY = 0
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        // Hide Settings immediately so a user cannot interact with a zombie
        // "Stopped" window while Night Shift restore finishes on quit.
        settingsWindow?.window?.orderOut(nil)
        // Stop producers of new adb work and retire the stream before waiting
        // for its Eye comfort restore. AppKit keeps handling events meanwhile.
        stopMomentumScroll()
        statusRefreshTimer?.invalidate()
        statusRefreshTimer = nil
        replugRecoveryEndTimer?.invalidate()
        replugRecoveryEndTimer = nil
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
        // Flush any debounced brightness persist so the last drag position
        // is not lost to the debounce window on quit.
        nativeBrightness?.flushPersistedLevel()
        stopServer()
        Task { @MainActor in
            await nightShiftMirror.finishReleaseForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancellables.removeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
}

// MARK: - Menu bar quick actions

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // Live status line (not clickable)
        let statusTitle: String
        if isStartingServer {
            statusTitle = "🟡 Starting SideTab…"
        } else if runtime.isRunning {
            if runtime.clientConnected {
                let device = runtime.currentWirelessDevice ?? "tablet"
                statusTitle = "🟢 Connected — \(device)"
            } else {
                statusTitle = "🟡 Waiting for tablet on port \(settings.port)"
            }
        } else if !settings.permitsConnection(mode: settings.connectionMode) {
            statusTitle = "⚪️ Wireless blocked — consent required"
        } else {
            statusTitle = "⚪️ Server stopped"
        }
        let statusLine = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        if let detail = ConnectionSummary(settings: settings, runtime: runtime, isStarting: isStartingServer).detail {
            let detailLine = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
            detailLine.isEnabled = false
            menu.addItem(detailLine)
        }
        menu.addItem(.separator())

        // Start / Stop
        let toggle = NSMenuItem(
            title: (runtime.isRunning || isStartingServer) ? "Stop Streaming" : "Start Streaming",
            action: #selector(toggleServerFromMenu),
            keyEquivalent: "t"
        )
        toggle.target = self
        // Always enabled: gating Start on hasScreenRecordingPermission made the
        // item unreachable for a user who had never granted it, and
        // CGRequestScreenCaptureAccess() is only reachable from the settings
        // window. startServer() already handles the not-granted case.
        toggle.isEnabled = true
        menu.addItem(toggle)

        // Connection mode (switching while running restarts the server, same
        // as changing it in the settings window)
        let modeMenu = NSMenu()
        modeMenu.autoenablesItems = false
        let usb = NSMenuItem(title: "USB", action: #selector(selectUSBMode), keyEquivalent: "")
        usb.target = self
        usb.state = settings.connectionMode == .usb ? .on : .off
        modeMenu.addItem(usb)
        let wireless = NSMenuItem(title: "Wireless (unencrypted)", action: #selector(selectWirelessMode), keyEquivalent: "")
        wireless.target = self
        wireless.state = settings.connectionMode == .wireless ? .on : .off
        modeMenu.addItem(wireless)
        let modeItem = NSMenuItem(title: "Connection Mode", action: nil, keyEquivalent: "")
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        // Manual recovery for a wedged ADB server. The automatic checklist
        // never runs `adb kill-server` on purpose, so this is the only
        // in-app way out of a stuck USB bridge.
        let repairUSB = NSMenuItem(
            title: runtime.usbRepairInFlight ? "Repairing USB Bridge…" : "Repair USB Bridge",
            action: #selector(repairUSBBridge),
            keyEquivalent: ""
        )
        repairUSB.target = self
        repairUSB.isEnabled = settings.connectionMode == .usb
            && !runtime.usbRepairInFlight
            && !(runtime.isRunning && runtime.clientConnected)
        menu.addItem(repairUSB)

        let brightnessItem = NSMenuItem()
        let brightnessView = BrightnessMenuItemView(
            level: nativeBrightness?.level ?? UInt8(NativeBrightnessController.persistedLevel)
        )
        brightnessView.onChange = { [weak self] level in
            self?.nativeBrightness?.setLevel(level)
        }
        brightnessItem.view = brightnessView
        menu.addItem(brightnessItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: "s")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit SideTab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

// MARK: - Start/stop coordination

/// Cancellation token and reentrancy latch for startServer().
///
/// startServer() runs on the Swift cooperative pool (AppDelegate is not
/// @MainActor-inferred) while stopServer() runs on the main thread, so the two
/// touch the same properties with no scheduler relationship. The generation is
/// captured at the start of an attempt and re-checked after every await;
/// stopServer() bumps it and the in-flight attempt rolls itself back instead of
/// resurrecting the display, server, capture pipeline and idle-sleep assertion.
///
/// `begin`/`finish` are lock-guarded rather than actor-hopped on purpose: the
/// latch has to be released synchronously with the exit path. Resetting it from
/// an unstructured `Task { @MainActor in }` enqueued it after the caller's
/// continuation, and a connection-mode change landing in that window already ran
/// stopServer() — so the restart was rejected as "already starting" and the app
/// was left stopped with no error shown.
final class StartGeneration: @unchecked Sendable {
    struct Token: Equatable {
        let value: UInt64
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var newestAttempt: UInt64 = 0
    private var inFlight: UInt64?

    var hasInFlightStart: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight != nil
    }

    /// nil when a start attempt already holds the latch.
    func begin() -> Token? {
        lock.lock()
        defer { lock.unlock() }
        guard inFlight == nil else { return nil }
        generation &+= 1
        newestAttempt = generation
        inFlight = generation
        return Token(value: generation)
    }

    /// Release the latch, but only for the attempt that still owns it.
    func finish(_ token: Token) {
        lock.lock()
        defer { lock.unlock() }
        if inFlight == token.value {
            inFlight = nil
        }
    }

    /// stopServer(): every in-flight attempt is stale from here on.
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        inFlight = nil
    }

    func isCurrent(_ token: Token) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight == token.value
    }

    /// True once a LATER attempt has claimed the pipeline, so a stale rollback
    /// must not clear the running state that now belongs to that session. Note
    /// that `cancel()` alone does not supersede an attempt: a start that is
    /// merely cancelled still owns the state its own teardown must reset.
    func isSuperseded(_ token: Token) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return newestAttempt > token.value
    }
}

/// Main-actor fence for StreamingServer's callbacks.
///
/// Every server callback runs on one of StreamingServer's own queues and then
/// hops to `@MainActor`. That hop can land after the session which produced it
/// ended, and — because the callbacks are the ONLY thing that publishes
/// `runtime.clientConnected` or decides to stop the host on a session timeout —
/// an un-fenced late callback silently resurrects a green "Connected" UI or
/// tears down a newer, healthy server.
///
/// Three independent fences apply, and all are required:
///
/// 1. **Server identity.** `adopt(_:)` records the exact server instance the
///    host published. A callback from a retired server is rejected forever,
///    even if that server is still draining its queues.
/// 2. **The server's own current session.** A callback carries the generation
///    that was current on the server's queue at invocation, and it is only
///    accepted while that is STILL the generation the server holds. This is
///    the fence the gate's own bookkeeping cannot provide: if a new session
///    (gen 12) is installed while the host's hop for the previous session's
///    timeout (gen 11) is still queued, gen 11 is newer than anything the gate
///    has applied, yet it would tear down a session that never went silent.
/// 3. **Monotonic application.** Within one server, `accepts` also rejects any
///    event older than the newest one already applied, so a connect that was
///    queued *before* a disconnect cannot publish after it.
///
/// `StartGeneration` cannot serve this purpose: `isCurrent(_:)` means "this
/// start attempt still holds the in-flight latch", which `finish(_:)` clears
/// the moment the server goes live. It answers a startup question, not a
/// "which session is this callback about" question.
struct ServerEventGate {
    private var activeServerID: ObjectIdentifier?
    private var newestGeneration: UInt64 = 0
    private(set) var acceptedEventCount = 0
    private(set) var rejectedEventCount = 0

    mutating func adopt(_ server: StreamingServer) {
        activeServerID = ObjectIdentifier(server)
        newestGeneration = 0
    }

    mutating func retire(_ server: StreamingServer?) {
        guard let server else { return }
        guard activeServerID == ObjectIdentifier(server) else { return }
        activeServerID = nil
    }

    /// True when a session-scoped event (connect, disconnect, timeout, stats)
    /// may still mutate host runtime state. `liveServer` is the server the host
    /// currently publishes; its session snapshot is read here, on the main
    /// actor, so an event is judged against the server's present truth and not
    /// only against what the host has already applied.
    mutating func accepts(
        _ event: StreamingServer.SessionEvent,
        liveServer: StreamingServer?
    ) -> Bool {
        guard let liveServer,
              event.serverID == activeServerID,
              ObjectIdentifier(liveServer) == event.serverID else { return reject() }
        guard event.sessionGeneration == liveServer.currentSessionSnapshot().generation else {
            return reject()
        }
        guard event.sessionGeneration >= newestGeneration else { return reject() }
        newestGeneration = event.sessionGeneration
        acceptedEventCount &+= 1
        return true
    }

    /// For events that are NOT scoped to a session — currently wireless
    /// pairing, which is reported before the session is installed. Only server
    /// identity applies: the device genuinely paired, and the handshake
    /// completing underneath the hop must not throw that away.
    mutating func acceptsFromActiveServer(_ event: StreamingServer.SessionEvent) -> Bool {
        guard event.serverID == activeServerID else { return reject() }
        acceptedEventCount &+= 1
        return true
    }

    private mutating func reject() -> Bool {
        rejectedEventCount &+= 1
        return false
    }
}

/// The pipeline objects one startServer() attempt created.
///
/// They are published into the AppDelegate properties so the touch, menu and
/// brightness paths can see them, but kept per attempt so a cancelled or failed
/// attempt tears down only what it built and never a session a newer start has
/// already published.
final class StartAttempt {
    var virtualDisplayManager: VirtualDisplayManager?
    var screenCapture: ScreenCapture?
    var streamingServer: StreamingServer?
    var idleSleepMonitor: IdleSleepMonitor?
    var brightnessMonitor: BrightnessMonitor?

    init(
        virtualDisplayManager: VirtualDisplayManager? = nil,
        screenCapture: ScreenCapture? = nil,
        streamingServer: StreamingServer? = nil,
        idleSleepMonitor: IdleSleepMonitor? = nil,
        brightnessMonitor: BrightnessMonitor? = nil
    ) {
        self.virtualDisplayManager = virtualDisplayManager
        self.screenCapture = screenCapture
        self.streamingServer = streamingServer
        self.idleSleepMonitor = idleSleepMonitor
        self.brightnessMonitor = brightnessMonitor
    }
}

/// Lock-guarded copy of the display transform for StreamingServer's network
/// queue. `onCodecNegotiated` runs synchronously on that queue immediately
/// before the display config is sent, so it cannot hop to the main actor, and
/// reading the published `settings` transform from there races the rotation sink.
final class DisplayTransformStore: @unchecked Sendable {
    struct Transform: Equatable {
        var rotation = 0
        var flipHorizontal = false
        var flipVertical = false
    }

    private let lock = NSLock()
    private var current = Transform()

    var snapshot: Transform {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func update(_ transform: Transform) {
        lock.lock()
        current = transform
        lock.unlock()
    }

    func update(rotation: Int, flipHorizontal: Bool, flipVertical: Bool) {
        update(Transform(
            rotation: rotation,
            flipHorizontal: flipHorizontal,
            flipVertical: flipVertical
        ))
    }
}

/// Value type for the debounced bitrate/quality Combine pipeline, so
/// `removeDuplicates()` can drop slider ticks that do not change the pair.
private struct BitrateQualitySettings: Equatable {
    let bitrate: Int
    let quality: String
}

/// Per-session cache of `CGDisplayBounds` for the active virtual display.
/// Touch/stylus handlers run on StreamingServer queues at up to 240 Hz, so
/// the cache is lock-guarded and keyed by display ID; it is invalidated on
/// `NSApplication.didChangeScreenParametersNotification` and at server
/// teardown. Only usable bounds are cached — a transient null while a
/// display is coming up must retry the IPC next event, not latch.
final class DisplayBoundsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedDisplayID: CGDirectDisplayID = 0
    private var cachedBounds: CGRect?

    func bounds(for displayID: CGDirectDisplayID) -> CGRect {
        lock.lock()
        defer { lock.unlock() }
        if cachedDisplayID == displayID, let cachedBounds {
            return cachedBounds
        }
        let bounds = CGDisplayBounds(displayID)
        if !bounds.isNull, bounds.width > 0, bounds.height > 0 {
            cachedDisplayID = displayID
            cachedBounds = bounds
        }
        return bounds
    }

    func invalidate() {
        lock.lock()
        cachedDisplayID = 0
        cachedBounds = nil
        lock.unlock()
    }
}

/// A wedged adb subprocess must not latch a "probe in progress" flag for the
/// life of the process: both the USB checklist and the self-healing reverse
/// repair skip all work while their flag is set, so one hang would disable them
/// permanently. Every flag set by a detached probe records its start time and is
/// force-cleared once this deadline passes.
enum BackgroundProbeWatchdog {
    /// Longest a probe may hold its flag: three sequential adb calls at
    /// ADBCommandRunner.defaultTimeout plus slack.
    static let defaultStaleAfter: TimeInterval = 20

    static func isStale(
        startedAt: Date?,
        now: Date,
        staleAfter: TimeInterval = defaultStaleAfter
    ) -> Bool {
        guard let startedAt else { return false }
        return now.timeIntervalSince(startedAt) >= staleAfter
    }
}
